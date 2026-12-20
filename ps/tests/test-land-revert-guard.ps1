# 2026-12-16: the LAND anti-revert guard.
#
# The defect it exists for, MEASURED: `origin/main` lost two lines from ps/devcloud/gate.ps1 (the
# -LocalOnly probe skip and the -TimeoutMin bound on the local run) - `Select-String` found 0 occurrences
# on main and 1 / 3 in a working copy - while every agent's own tree still had them. The same shape had
# earlier "reverted" the 6 wave-4 domains of scripts/training/domain-coverage.json: a topic built on a
# base older than main carries the OLDER blob of a file it touched, so landing it deletes what main gained
# meanwhile. `publish` has refused exactly that since it exists ("would revert work that landed on
# origin/main after your base"); the LAND had no such check, so the same defect a publish blocks could
# still reach main through a land.
#
# The guard is a DETECTOR over the finished result (HEAD) versus origin/<onto>, with the topic's own
# merge-base deciding which of main's lines the topic could not have intended to delete. This suite pins
# the detector itself, on a real fixture repository:
#   A. a result that drops a line main gained after the fork IS reported, naming the path;
#   B. a result identical to main is NOT (no false alarm on an ordinary land);
#   C. a removal of a line the topic SAW at its base (main did not move that path) is NOT - a legitimate
#      delete must still land;
#   D. a path main ADDED after the fork and the result deletes IS reported (the worse case);
#   E. AGENTQ_NO_LAND_REVERT_GUARD=1 is off (the documented escape hatch).
# Non-vacuity: the same fixture is run with the guard's intersection emptied, and pin A must go RED.
[CmdletBinding(PositionalBinding = $false)]
param([string]$V2 = (Join-Path $PSScriptRoot '..\bin\agentq-v2.ps1'))
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Check([string]$name, $ok, [string]$extra = '') {
  if ($ok) { $script:pass++; Write-Host "PASS $name" }
  else { $script:fail++; Write-Host "FAIL $name$(if ($extra) { ' - ' + $extra })" }
}
$V2 = (Resolve-Path $V2).Path
$raw = Get-Content -LiteralPath $V2 -Raw
Check 'agentq-v2.ps1 is readable' ($raw.Length -gt 1000) $V2

# extract the two functions the guard uses (the suite's idiom: no dot-source of a 5000-line script)
function Get-Fn([string]$text, [string]$name) {
  # `\b` rather than `\(`: a function declared with NO parameter list (`function Get-GateSlowSec {`) has no
  # parenthesis, and the old anchor silently returned '' for it - which the suite then reported as
  # "not extracted", i.e. the pin refused to be vacuous instead of passing on an empty body.
  $m = [regex]::Match($text, "(?ms)^function $name\b.*?^\}")
  if (-not $m.Success) { return '' }
  $m.Value
}
$fnMap = Get-Fn $raw 'Get-PubTreeMap'
$fnGuard = Get-Fn $raw 'Test-LandRevert'
Check 'Get-PubTreeMap extracted' ($fnMap.Length -gt 50)
Check 'Test-LandRevert extracted' ($fnGuard.Length -gt 500)
if (-not $fnMap -or -not $fnGuard) { Write-Host "--- $pass pass / $fail fail"; exit 1 }

# ---- F. the slow-gate note (same file, same commit: the land must SAY how long its gate took) ------
# Owner ask 2026-12-16: "a gate over ~15 min must be visible from the machinery, not from another agent's
# report". The decision is pure, so it is pinned here instead of inside a whole land run.
$fnSlowGet = Get-Fn $raw 'Get-GateSlowSec'
$fnSlowTest = Get-Fn $raw 'Test-GateSlow'
Check 'Get-GateSlowSec extracted' ($fnSlowGet.Length -gt 50)
Check 'Test-GateSlow extracted' ($fnSlowTest.Length -gt 50)

# stubs: the guard reads one config switch and one property off the pick objects
$script:cfg = @{}
function Get-Config { $script:cfg }
function P($o, $k, $d = $null) {
  if ($null -eq $o) { return $d }
  if ($o -is [Collections.IDictionary]) { if ($o.Contains($k)) { return $o[$k] } else { return $d } }
  $pr = $o.PSObject.Properties[$k]
  if ($pr) { return $pr.Value }
  $d
}
. ([scriptblock]::Create($fnMap))
. ([scriptblock]::Create($fnGuard))
. ([scriptblock]::Create($fnSlowGet))
. ([scriptblock]::Create($fnSlowTest))

# ---- F. the slow-gate threshold, in every direction ------------------------------------------------
$script:cfg = @{}
Check 'default threshold is 900 s' ((Get-GateSlowSec) -eq 900) "got=$(Get-GateSlowSec)"
Check 'a gate AT the threshold is not slow' (-not (Test-GateSlow 900)) 'exactly 900 must not fire'
Check 'a gate OVER the threshold is slow' (Test-GateSlow 901) '901 must fire'
$script:cfg = @{ gateSlowSec = 60 }
Check 'gateSlowSec from config is honoured' ((Get-GateSlowSec) -eq 60 -and (Test-GateSlow 120)) "got=$(Get-GateSlowSec)"
$script:cfg = @{ gateSlowSec = 0 }
Check 'gateSlowSec 0 DISABLES the note (never fires)' (-not (Test-GateSlow 99999)) 'disabled must not fire'
$script:cfg = @{ gateSlowSec = -1 }
Check 'a negative gateSlowSec also disables it' (-not (Test-GateSlow 99999)) 'negative must not fire'
$script:cfg = @{ gateSlowSec = @{ agentq = 60; '*' = 300 } }
Check 'a gateSlowSec map is read per repo, "*" for the rest' ((Get-GateSlowSec 'agentq') -eq 60 -and (Get-GateSlowSec 'codai') -eq 300 -and (Test-GateSlow 120 'agentq') -and -not (Test-GateSlow 120 'codai')) "agentq=$(Get-GateSlowSec 'agentq') codai=$(Get-GateSlowSec 'codai')"
$script:cfg = @{ gateSlowSec = @{ agentq = 60 } }
Check 'a repo absent from the map (and no "*") keeps 900' ((Get-GateSlowSec 'codai') -eq 900 -and (Get-GateSlowSec) -eq 900) "codai=$(Get-GateSlowSec 'codai')"
$script:cfg = @{}
# the land must actually CALL the decision, not re-inline it: the whole point of extracting it
Check 'the land uses Test-GateSlow (not an inline comparison)' (@([regex]::Matches($raw, 'if \(Test-GateSlow \$script:GateSec \$repo\.Name\)')).Count -eq 1) 'the land must call the pinned function'
Check 'the gate duration is journalled on SUCCESS too (land-gate-ok)' (@([regex]::Matches($raw, "'land-gate-ok'")).Count -ge 1) 'only failures used to be journalled'

# ---- G. the machinery rows may read ONLY what the file defines BEFORE them (2026-12-17) -------------
# The exact defect this pins: the land-gate-ok row read `$narrowed` - a variable that exists only on a
# sibling's in-flight line, not on main - so under StrictMode the FIRST read threw and EVERY real land
# died inside its own gate (post-land hook 45/6, land batch, land pregate; found by the land pre-gate
# itself). Text-only, order-aware: every $var the two rows read must be assigned earlier in the SAME
# file, be a foreach/param/function binding, or be an automatic/env name.
$rows = @(($raw -split "`r?`n") | Where-Object { $_ -match "event = 'land-gate-ok'" -or $_ -match 'land: NOTE - the gate took' })
Check 'the two machinery rows are present, once each' ($rows.Count -eq 2) ("found=$($rows.Count)")
foreach ($row in $rows) {
  $all = $raw -split "`r?`n"
  $idx = [array]::IndexOf($all, $row)
  $before = ($all[0..($idx - 1)]) -join "`n"
  $assigned = [System.Collections.Generic.HashSet[string]]::new()
  foreach ($m in [regex]::Matches($before, '(?m)^\s*\$([A-Za-z_][A-Za-z0-9_:]*)\s*=')) { [void]$assigned.Add($m.Groups[1].Value) }
  foreach ($m in [regex]::Matches($before, '(?m)foreach\s*\(\s*\$([A-Za-z_][A-Za-z0-9_:]*)')) { [void]$assigned.Add($m.Groups[1].Value) }
  foreach ($m in [regex]::Matches($before, '(?m)\bparam\s*\(([^)]*)\)')) { foreach ($p in [regex]::Matches($m.Groups[1].Value, '\$([A-Za-z_][A-Za-z0-9_:]*)')) { [void]$assigned.Add($p.Groups[1].Value) } }
  foreach ($m in [regex]::Matches($before, '(?m)function\s+[A-Za-z_][A-Za-z0-9_-]*\s*\(([^)]*)\)')) { foreach ($p in [regex]::Matches($m.Groups[1].Value, '\$([A-Za-z_][A-Za-z0-9_:]*)')) { [void]$assigned.Add($p.Groups[1].Value) } }
  $auto = @('_', 'null', 'true', 'false', 'args', 'PSCmdlet', 'MyInvocation', 'PSScriptRoot', 'PSCommandPath', 'LASTEXITCODE', 'Error', 'Host', 'input', 'this')
  $refs = @([regex]::Matches($row, '\$\{?([A-Za-z_][A-Za-z0-9_:]*)\}?') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
  $missing = @($refs | Where-Object { $_ -notlike 'env:*' -and $_ -notin $auto -and -not $assigned.Contains($_) })
  Check 'every variable a machinery row reads is defined earlier in the file' ($missing.Count -eq 0) ("row='" + $row.Trim().Substring(0, [Math]::Min(30, $row.Trim().Length)) + "...' reads not defined earlier: " + ($missing -join ', '))
}

# ---- fixture: one repo, a topic that forked BEFORE main gained its line ----------------------------
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqrev-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'
$env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
& git init -q --bare -b main $bare
& git init -q -b main $repo
Set-Content -LiteralPath (Join-Path $repo 'a.txt') -Value "A`n" -NoNewline -Encoding ascii
Set-Content -LiteralPath (Join-Path $repo 'keep.txt') -Value "K1`nK2`n" -NoNewline -Encoding ascii
& git -C $repo add -A; & git -C $repo commit -qm base
& git -C $repo remote add origin $bare; & git -C $repo push -q -u origin main 2>$null
$env:GIT_CONFIG_COUNT = '1'; $env:GIT_CONFIG_KEY_0 = 'advice.detachedHead'; $env:GIT_CONFIG_VALUE_0 = 'false'
# the TOPIC forks here - before main gains MAIN-NEW
& git -C $repo branch -q topic/x
# main gains a line on a.txt (the "landed after your base" line) and a whole new file
Set-Content -LiteralPath (Join-Path $repo 'a.txt') -Value "A`nMAIN-NEW`n" -NoNewline -Encoding ascii
Set-Content -LiteralPath (Join-Path $repo 'new.txt') -Value "NEW`n" -NoNewline -Encoding ascii
& git -C $repo add -A; & git -C $repo commit -qm 'main gains MAIN-NEW and new.txt'
& git -C $repo push -q origin main 2>$null
& git -C $repo fetch -q origin 2>$null

$pick = { [pscustomobject]@{ branch = 'topic/x'; ref = 'refs/heads/topic/x' } }

# ---- A. the result DROPS the line main gained after the fork -> reported --------------------------
& git -C $repo checkout -q -B badresult topic/x
Set-Content -LiteralPath (Join-Path $repo 'a.txt') -Value "A`n" -NoNewline -Encoding ascii   # the stale copy, no MAIN-NEW
& git -C $repo add -A; & git -C $repo commit -qm 'stale rewrite of a.txt'
$resA = @(Test-LandRevert $repo 'main' @(& $pick))
Check 'A1 a result that drops a line main gained after the fork IS reported' ($resA.Count -ge 1) ($resA -join ' | ')
Check 'A2 the report names the path' (@($resA | Where-Object { $_ -match '^a\.txt ' }).Count -ge 1) ($resA -join ' | ')
Check 'A3 the report says how many lines would go' (@($resA | Where-Object { $_ -match '1 line\(s\)' }).Count -ge 1) ($resA -join ' | ')

# ---- B. the result IS main (an ordinary land) -> silent ------------------------------------------
& git -C $repo checkout -q main; & git -C $repo reset -q --hard origin/main
$resB = @(Test-LandRevert $repo 'main' @(& $pick))
Check 'B1 a result identical to origin/main is NOT reported (no false alarm)' ($resB.Count -eq 0) ($resB -join ' | ')

# ---- C. a LEGITIMATE removal (a line the topic saw at its base) is NOT reported -------------------
# main did NOT move keep.txt since the fork, so a topic that deletes K2 is doing what it meant to do.
& git -C $repo checkout -q -B legit topic/x
Set-Content -LiteralPath (Join-Path $repo 'keep.txt') -Value "K1`n" -NoNewline -Encoding ascii
& git -C $repo add -A; & git -C $repo commit -qm 'delete K2 on purpose'
& git -C $repo checkout -q -B legresult origin/main
& git -C $repo cherry-pick -q 'legit' 2>$null
$resC = @(Test-LandRevert $repo 'main' @(& $pick))
Check 'C1 a removal of a line the topic SAW at its base is NOT reported' ($resC.Count -eq 0) ($resC -join ' | ')

# ---- D. a path main ADDED after the fork that the result deletes -> reported ---------------------
& git -C $repo checkout -q -B delresult origin/main
Remove-Item -LiteralPath (Join-Path $repo 'new.txt') -Force
& git -C $repo add -A; & git -C $repo commit -qm 'delete the file main added after the fork'
$resD = @(Test-LandRevert $repo 'main' @(& $pick))
Check 'D1 a file main ADDED after the fork that the result deletes IS reported' (@($resD | Where-Object { $_ -match '^new\.txt ' }).Count -ge 1) ($resD -join ' | ')

# ---- E. the documented escape hatch ---------------------------------------------------------------
& git -C $repo checkout -q badresult
$env:AGENTQ_NO_LAND_REVERT_GUARD = '1'
$resE = @(Test-LandRevert $repo 'main' @(& $pick))
Remove-Item Env:\AGENTQ_NO_LAND_REVERT_GUARD -ErrorAction SilentlyContinue
Check 'E1 AGENTQ_NO_LAND_REVERT_GUARD=1 turns the guard off' ($resE.Count -eq 0) ($resE -join ' | ')

# ---- MUTATION: empty the intersection and pin A must go RED ---------------------------------------
$mut = $fnGuard.Replace('$lost = @($tipAdds | Where-Object { $dropped -contains $_ })', '$lost = @()')
Check 'MUTATION-1 anchor found (the lost-lines intersection)' ($mut -cne $fnGuard)
$sb = [scriptblock]::Create($fnMap + "`n" + $mut)
. $sb
Check 'MUTATION anchor redefinition applied' ((Get-Command Test-LandRevert).Definition -match '\$lost = @\(\)')
& git -C $repo checkout -q badresult
$resM = @(Test-LandRevert $repo 'main' @(& $pick))
Check 'MUTATION: no intersection -> pin A1 goes RED (the check is not vacuous)' (@($resM | Where-Object { $_ -match '^a\.txt ' }).Count -eq 0) ($resM -join ' | ')

Pop-Location -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "--- $pass pass / $fail fail"
if ($fail) { exit 1 }
Write-Output 'ALL PASS'
exit 0
