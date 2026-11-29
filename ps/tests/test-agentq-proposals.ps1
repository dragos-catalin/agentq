# Suite for agentq-proposals.ps1 (owner 2026-11-29: "proposals must not queue").
# The tool is READ-ONLY except `disposition`, which must write ONLY a sidecar and never touch the
# proposal file. This suite locks: an empty queue, a one-proposal queue, duplicate detection on a
# NORMALISED key (case + punctuation + whitespace), `stale -Days 0` returning everything, a disposition
# that produces a parseable sidecar and shows up in `list`, idempotent re-disposition (keeps `at`) plus
# `-Update` (new `at`), a missing target exiting 2, and `verify` PASS on a clean queue / FAIL on a broken
# sidecar. Every fixture lives in a UNIQUE temp subdirectory (two sessions can write the same filename in
# a shared dir) and is removed in finally.
param([string]$Tool = (Join-Path $PSScriptRoot '..\bin\agentq-proposals.ps1'))
$ErrorActionPreference = 'Stop'
$Tool = (Resolve-Path $Tool).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqprop-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function Run([string[]]$a) {
  $o = @(& pwsh -NoProfile -File $Tool @a 2>&1 | ForEach-Object { "$_" }) -join "`n"
  $c = $LASTEXITCODE
  [pscustomobject]@{ code = $c; out = $o }
}
function Put([string]$file, [string]$text) {
  [IO.Directory]::CreateDirectory((Split-Path -Parent $file)) | Out-Null
  [IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding($false)))
}
function IsoAgo([double]$days) { (Get-Date).ToUniversalTime().AddDays(-$days).ToString('o') }
function PropJson([string]$rule, [string]$reason, [string]$by, [string]$at) {
  [ordered]@{ rule = $rule; reason = $reason; created_by = $by; created_at = $at; evidence = @('fixture') } | ConvertTo-Json
}
function Sha([string]$file) { (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash }

try {
  # ---- fixtures ----------------------------------------------------------------------------------
  $qone = Join-Path $tmp 'one'; [IO.Directory]::CreateDirectory($qone) | Out-Null
  $pOne = Join-Path $qone '01TESTONE20260101.proposal.json'
  Put $pOne (PropJson 'alpha rule' "First reason line.`nSecond line that must be folded to one." 'agent:a' (IsoAgo 5))

  $qdup = Join-Path $tmp 'dup'; [IO.Directory]::CreateDirectory($qdup) | Out-Null
  Put (Join-Path $qdup '01TESTDUPA20260102.proposal.json') (PropJson 'Beta Rule!' 'Same reason, with punctuation.' 'agent:b' (IsoAgo 10))
  Put (Join-Path $qdup '01TESTDUPB20260103.proposal.json') (PropJson 'beta rule' 'same reason with punctuation' 'agent:c' (IsoAgo 3))
  Put (Join-Path $qdup '01TESTUNIQ20260104.proposal.json') (PropJson 'gamma rule' 'a completely unique reason' 'agent:d' (IsoAgo 2))
  Put (Join-Path $qdup '01TESTMORE20260106.proposal.json') (PropJson 'delta rule' 'yet another distinct reason' 'agent:e' (IsoAgo 1))

  $qempty = Join-Path $tmp 'empty'; [IO.Directory]::CreateDirectory($qempty) | Out-Null

  # ---- 0: empty queue ----------------------------------------------------------------------------
  $r = Run @('list', '-Queue', $qempty, '-Json')
  Check '0 empty list exits 0' ($r.code -eq 0) "exit=$($r.code) $($r.out)"
  $j = $r.out | ConvertFrom-Json
  Check '0a empty list count 0' ($j.count -eq 0) "count=$($j.count)"
  $r = Run @('dupes', '-Queue', $qempty, '-Json')
  Check '0b empty dupes = 0 groups' (($r.code -eq 0) -and (($r.out | ConvertFrom-Json).groups.Count -eq 0))
  $r = Run @('verify', '-Queue', $qempty)
  Check '0c verify on empty queue PASS * exit 0' (($r.code -eq 0) -and ($r.out -match '(?m)^PASS$')) "exit=$($r.code) $($r.out)"
  $r = Run @('verify', '-Queue', (Join-Path $tmp 'does-not-exist'))
  Check '0d verify on missing queue FAIL * exit 1' (($r.code -eq 1) -and ($r.out -match '(?m)^FAIL$')) "exit=$($r.code) $($r.out)"

  # ---- 1: a queue with one proposal --------------------------------------------------------------
  $before = Sha $pOne
  $r = Run @('list', '-Queue', $qone, '-Json')
  Check '1 one list exits 0' ($r.code -eq 0) "exit=$($r.code)"
  $j = $r.out | ConvertFrom-Json
  Check '1a one list count 1 + id' (($j.count -eq 1) -and (@($j.proposals)[0].id -eq '01TESTONE20260101')) "count=$($j.count)"
  Check '1b reason folded to one line' (@($j.proposals)[0].reason -notmatch "`n" -and (@($j.proposals)[0].reason -match 'First reason line')) "reason=$(@($j.proposals)[0].reason)"
  Check '1c list is read-only (proposal hash unchanged)' ((Sha $pOne) -eq $before)
  $r = Run @('stale', '-Days', '0', '-Queue', $qone, '-Json')
  Check '1d stale -Days 0 returns everything' (($r.code -eq 0) -and (($r.out | ConvertFrom-Json).count -eq 1))
  $r = Run @('stale', '-Days', '7', '-Queue', $qone, '-Json')
  Check '1e stale -Days 7 excludes a 5-day proposal' (($r.code -eq 0) -and (($r.out | ConvertFrom-Json).count -eq 0))

  # ---- 2: duplicates (normalised key) ------------------------------------------------------------
  $r = Run @('dupes', '-Queue', $qdup, '-Json')
  Check '2 dupes exits 0' ($r.code -eq 0) "exit=$($r.code)"
  $j = $r.out | ConvertFrom-Json
  Check '2a exactly one duplicate group' (@($j.groups).Count -eq 1) "groups=$(@($j.groups).Count)"
  $g = @($j.groups)[0]
  Check '2b group has 2 members, oldest first' (($g.count -eq 2) -and ($g.ids[0] -eq '01TESTDUPA20260102') -and ($g.ids[1] -eq '01TESTDUPB20260103')) "ids=$($g.ids -join ',')"
  $r = Run @('stale', '-Days', '7', '-Queue', $qdup, '-Json')
  Check '2c stale -Days 7 keeps only the 10-day one' (($r.out | ConvertFrom-Json).count -eq 1)
  $r = Run @('stale', '-Days', '0', '-Queue', $qdup, '-Json')
  Check '2d stale -Days 0 keeps all four' (($r.out | ConvertFrom-Json).count -eq 4)

  # ---- 3: disposition ----------------------------------------------------------------------------
  $r = Run @('disposition', '-Id', '01TESTONE20260101', '-State', 'applied', '-By', 'agent:test', '-Note', 'went in', '-Queue', $qone)
  Check '3 disposition exits 0' ($r.code -eq 0) "exit=$($r.code) $($r.out)"
  $side = Join-Path $qone '01TESTONE20260101.disposition.json'
  Check '3a sidecar created' (Test-Path -LiteralPath $side)
  $d = $null; try { $d = Get-Content -LiteralPath $side -Raw | ConvertFrom-Json } catch { }
  Check '3b sidecar parses with id/state/by/at/note' ($d -and $d.id -eq '01TESTONE20260101' -and $d.state -eq 'applied' -and $d.by -eq 'agent:test' -and "$($d.note)" -eq 'went in' -and "$($d.at)")
  Check '3c disposition did NOT modify the proposal file' ((Sha $pOne) -eq $before)
  $r = Run @('list', '-Queue', $qone, '-Json')
  Check '3d list shows the disposition' ((($r.out | ConvertFrom-Json | ForEach-Object { $_.proposals })[0].disposition.state) -eq 'applied')
  $at1 = "$($d.at)"
  # idempotent: re-writing (even a different state) without -Update keeps `at`
  $r = Run @('disposition', '-Id', '01TESTONE20260101', '-State', 'not-needed', '-By', 'agent:test2', '-Queue', $qone)
  $d2 = Get-Content -LiteralPath $side -Raw | ConvertFrom-Json
  Check '3e re-disposition is idempotent, keeps at' (($r.code -eq 0) -and ("$($d2.at)" -eq $at1) -and ($d2.state -eq 'not-needed') -and ($d2.by -eq 'agent:test2')) "at=$($d2.at) at1=$at1"
  Start-Sleep -Milliseconds 1100
  $r = Run @('disposition', '-Id', '01TESTONE20260101', '-State', 'applied', '-By', 'agent:test', '-Update', '-Queue', $qone)
  $d3 = Get-Content -LiteralPath $side -Raw | ConvertFrom-Json
  Check '3f -Update refreshes at' (($r.code -eq 0) -and ("$($d3.at)" -ne $at1)) "at=$($d3.at)"
  # a missing target exits 2 and writes nothing
  $r = Run @('disposition', '-Id', 'NOSUCHID', '-State', 'applied', '-By', 'agent:x', '-Queue', $qone)
  Check '3g missing target exits 2' ($r.code -eq 2) "exit=$($r.code) $($r.out)"
  Check '3h missing target wrote no sidecar' (-not (Test-Path -LiteralPath (Join-Path $qone 'NOSUCHID.disposition.json')))
  $r = Run @('disposition', '-Id', '01TESTONE20260101', '-By', 'agent:x', '-Queue', $qone)
  Check '3i missing -State exits 2' ($r.code -eq 2) "exit=$($r.code)"
  $r = Run @('disposition', '-Id', '01TESTONE20260101', '-State', 'bogus-state', '-By', 'agent:x', '-Queue', $qone)
  Check '3j unknown -State exits 2' ($r.code -eq 2) "exit=$($r.code)"
  $r = Run @('disposition', '-Id', '01TESTONE20260101', '-State', 'applied', '-Queue', $qone)
  Check '3k missing -By exits 2' ($r.code -eq 2) "exit=$($r.code)"

  # ---- 4: verify ---------------------------------------------------------------------------------
  $r = Run @('verify', '-Queue', $qdup)
  Check '4 verify clean queue PASS * exit 0' (($r.code -eq 0) -and ($r.out -match '(?m)^PASS$')) "exit=$($r.code) $($r.out)"
  $r = Run @('verify', '-Queue', $qone, '-Json')
  Check '4a verify -Json parseable + pass true' (($r.code -eq 0) -and (($r.out | ConvertFrom-Json).pass -eq $true))
  # a malformed sidecar is a problem
  $qbad = Join-Path $tmp 'bad'; [IO.Directory]::CreateDirectory($qbad) | Out-Null
  Put (Join-Path $qbad '01TESTBAD20260105.proposal.json') (PropJson 'x' 'y' 'agent:z' (IsoAgo 1))
  Put (Join-Path $qbad '01TESTBAD20260105.disposition.json') '{ "id": "01TESTBAD20260105", "state":'
  $r = Run @('verify', '-Queue', $qbad)
  Check '4b verify FAILs on a malformed sidecar (exit 1)' (($r.code -eq 1) -and ($r.out -match '(?m)^FAIL')) "exit=$($r.code) $($r.out)"

  # ---- 5: usage ----------------------------------------------------------------------------------
  $r = Run @('nosuchverb')
  Check '5 unknown verb exits 2' ($r.code -eq 2) "exit=$($r.code)"
  $r = Run @('help')
  Check '5a help exits 0 and lists verbs' (($r.code -eq 0) -and ($r.out -match 'disposition'))
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
