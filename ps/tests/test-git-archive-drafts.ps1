# Proof suite for bin/git-archive-drafts.ps1 - the resolution path for stale unowned drafts.
# It runs ONE case definition against the real tool (which must pass every property) and then against four
# MUTATED copies (each must break at least one property, i.e. be killed). Exit 0 only if both hold.
#
# Properties asserted by a case:
#   (1) phantom       - a tracked-but-missing file whose folder has not changed for days is RESTORED
#                       byte-identical to HEAD;
#   (2) liveleft      - a tracked-but-missing file whose folder changed SECONDS ago is NOT restored (the tool
#                       must never fight the session doing the deleting);
#   (3) oneref        - exactly one refs/heads/drafts/<repo>/<ts> ref was created;
#   (4) bytes         - the archived bytes are exactly the draft bytes;
#   (5) clean         - the archived path returned to HEAD in the worktree;
#   (6) nodup         - a repeated run with the same content creates no second ref and says "nothing new".
param([string]$Sut = (Join-Path (Split-Path $PSScriptRoot -Parent) 'bin\git-archive-drafts.ps1'))
$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Sut)) { Write-Output "FAIL suite: script under test not found at $Sut"; exit 2 }
$fail = 0
function Check([bool]$ok, [string]$what) { if ($ok) { Write-Output "PASS $what" } else { Write-Output "FAIL $what"; $script:fail++ } }

function New-Fixture {
  $root = Join-Path ([IO.Path]::GetTempPath()) ('ad-suite-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
  New-Item -ItemType Directory -Path $root | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $root 'old') | Out-Null
  & git.exe init -q $root
  & git.exe -C $root config core.autocrlf false
  & git.exe -C $root config user.name t
  & git.exe -C $root config user.email t@t
  Set-Content -LiteralPath (Join-Path $root 'old/phantom.txt') -Value 'PHANTOM' -NoNewline
  Set-Content -LiteralPath (Join-Path $root 'fresh.txt') -Value 'FRESH' -NoNewline
  Set-Content -LiteralPath (Join-Path $root 'b.txt') -Value 'BBB' -NoNewline
  & git.exe -C $root add -A
  & git.exe -C $root commit -q -m base
  Remove-Item -LiteralPath (Join-Path $root 'old/phantom.txt') -Force
  (Get-Item -LiteralPath (Join-Path $root 'old')).LastWriteTime = (Get-Date).AddHours(-48)
  Remove-Item -LiteralPath (Join-Path $root 'fresh.txt') -Force
  Set-Content -LiteralPath (Join-Path $root 'b.txt') -Value 'BBB-MODIFIED' -NoNewline
  (Get-Item -LiteralPath (Join-Path $root 'b.txt')).LastWriteTime = (Get-Date).AddHours(-48)
  $root
}

  # A MUTANT can hang forever (measured 2026-12-16 in the land gate: this suite was killed by the runner's 25-min
  # cap at 1552 s with 6 properties and 1 mutant already green - the next mutant never terminated, and a suite that
  # eats the cap blocks every land). Every run of the tool is bounded; a hang is reported as `hang` so the caller can
  # name it, counts as a KILL for a mutant, and is a hard failure for the baseline (a tool that never returns is broken).
  function Invoke-Bounded([string]$sut, [string]$repo, [int]$TimeoutSec) {
    $j = Start-Job -ArgumentList (, @('-NoProfile', '-File', $sut, '-Repo', $repo, '-IdleHours', '24', '-Push')) -ScriptBlock {
      param($a) & pwsh @a 2>&1 | ForEach-Object { "$_" }
    }
    $done = $null -ne (Wait-Job $j -Timeout $TimeoutSec)
    $out = @(Receive-Job $j -ErrorAction SilentlyContinue)
    if (-not $done) { Stop-Job $j -ErrorAction SilentlyContinue }
    Remove-Job $j -Force -ErrorAction SilentlyContinue
    [pscustomobject]@{ out = $out; timedOut = (-not $done) }
  }

function Invoke-Case([string]$sut) {
  $root = New-Fixture
  try {
    $pBlob = (& git.exe -C $root rev-parse HEAD:old/phantom.txt).Trim()
    $r1 = Invoke-Bounded $sut $root 120
    if ($r1.timedOut) { return @{ hang = $true } }
    $refs = @(& git.exe -C $root for-each-ref --format='%(refname)' refs/heads/drafts | Where-Object { $_ -match '\S' })
    $res = [ordered]@{
      phantom  = (Test-Path -LiteralPath (Join-Path $root 'old/phantom.txt')) -and (((& git.exe -C $root hash-object -- old/phantom.txt).Trim()) -eq $pBlob)
      liveleft = -not (Test-Path -LiteralPath (Join-Path $root 'fresh.txt'))
      oneref   = ($refs.Count -eq 1)
      bytes    = ($refs.Count -eq 1) -and (((& git.exe -C $root show "$($refs[-1]):b.txt").Trim()) -eq 'BBB-MODIFIED')
      clean    = (@(& git.exe -C $root status --porcelain -uall | Where-Object { $_ -match 'b\.txt' }).Count -eq 0)
    }
    Set-Content -LiteralPath (Join-Path $root 'b.txt') -Value 'BBB-MODIFIED' -NoNewline
    (Get-Item -LiteralPath (Join-Path $root 'b.txt')).LastWriteTime = (Get-Date).AddHours(-48)
    $r2 = Invoke-Bounded $sut $root 120
    if ($r2.timedOut) { return @{ hang = $true } }
    $out2 = $r2.out
    $after = @(& git.exe -C $root for-each-ref --format='%(refname)' refs/heads/drafts | Where-Object { $_ -match '\S' }).Count
    $res.nodup = ($after -eq 1) -and (@($out2 | Where-Object { $_ -match 'nothing new' }).Count -ge 1)
    $h = @{}; foreach ($k in $res.Keys) { $h[$k] = $res[$k] }; $h.hang = $false; return $h
  } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Output '--- baseline: the real tool must satisfy every property ---'
$base = Invoke-Case $Sut
if ($base.hang) { Check $false 'baseline: the real tool returned within 120 s (it hung - a tool that never returns is broken)' }
else { foreach ($k in $base.Keys | Where-Object { $_ -ne 'hang' }) { Check ([bool]$base[$k]) "property $k" } }

Write-Output '--- mutation: each mutant must break at least one property ---'
$src = Get-Content -LiteralPath $Sut -Raw
$muts = @(
  @{ n = 'restore branch disabled'; from = "} elseif (RGitOk `$r (@('checkout-index', '-f', '--') + @(`$restore))) {"; to = '} elseif ($false) {' },
  @{ n = 'archive take disabled';   from = '    $take += $p'; to = '    $take += @()' },
  @{ n = 'live-deletion guard off'; from = 'if ($parAge -lt $TouchedWithinHours) {'; to = 'if ($parAge -lt -1) {' },
  @{ n = 'idempotence off';         from = 'if ($same) {'; to = 'if ($false) {' }
)
foreach ($m in $muts) {
  if ($src.IndexOf($m.from) -lt 0) { Check $false ("anchor present: " + $m.n); continue }
  $body = $src.Replace($m.from, $m.to)
  if ($body -eq $src) { Check $false ("mutation changed the source: " + $m.n); continue }
  $mf = Join-Path ([IO.Path]::GetTempPath()) ('ad-mut-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.ps1')
  Set-Content -LiteralPath $mf -Value $body -Encoding utf8NoBOM
  try {
    $r = Invoke-Case $mf
    $broken = if ($r.hang) { @('never-terminating') } else { @($r.Keys | Where-Object { $_ -ne 'hang' -and -not [bool]$r[$_] }) }
    $msg = if ($broken.Count) { "mutant KILLED: $($m.n) (broke: $($broken -join ','))" } else { "mutant SURVIVED - the suite is vacuous for: $($m.n)" }
    Check ($broken.Count -ge 1) $msg
  } finally { Remove-Item -LiteralPath $mf -Force -ErrorAction SilentlyContinue }
}
Write-Output ("=== test-git-archive-drafts: " + $(if ($fail -eq 0) { 'ALL PASS' } else { "$fail FAIL" }))
exit $fail
