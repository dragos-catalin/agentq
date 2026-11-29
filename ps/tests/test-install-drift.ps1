<#
.SYNOPSIS
  Every file install.ps1 maps out of this checkout must be byte-identical to the copy it installed
  (~\.copilot\<dst>). A silent drift means the live hooks and verbs an agent actually runs are not the
  reviewed tree - the "configured != registered != fires" class, now for the install itself.

    test-install-drift.ps1                 # exit 1 on any DRIFT (a differing file)
    test-install-drift.ps1 -Strict         # the strict caller (cron/CI) wants the failure; the land
                         # pool runs it ADVISORY (WARN + exit 0, never blocks a land)
    test-install-drift.ps1 -Install <path> -InstallRoot <dir>

  DRIFT (a file whose bytes differ) exits 1. MISSING (an installed file not there yet) is REPORTED and
  never fails: the map grows in the same slice as the file, so a fresh checkout is ahead of the installed
  tree until the next install. A missing install ROOT (a CI VM) is SKIP, exit 0. bin\agentq-config.json
  is MERGED by install.ps1, never copied, so it is SKIP - hashing it would report a phantom drift always.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
  [string]$Install,
  [string]$InstallRoot,
  [switch]$Strict
)
$ErrorActionPreference = 'Continue'

function Resolve-Subject([string[]]$Candidates) { foreach ($c in $Candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } } $null }
function Get-Pairs([string]$Body) {
  $out = New-Object System.Collections.Generic.List[object]
  foreach ($mm in [regex]::Matches($Body, "'([^']+)'\s*=\s*'([^']+)'")) {
    $out.Add([pscustomobject]@{ Src = $mm.Groups[1].Value; Dst = $mm.Groups[2].Value })
  }
  $out
}
# The install map (ps\<src> -> <dst>) plus the tools\ arm install.ps1 keeps out of $map. Both are
# [ordered]@{} literals, so one parser reads both; comment lines are dropped so a comment can never
# add a phantom pair.
function Get-MapEntries([string]$InstallPath) {
  $text = Get-Content -LiteralPath $InstallPath -Raw
  $all = New-Object System.Collections.Generic.List[object]
  $m = [regex]::Match($text, '(?ms)\$map\s*=\s*\[ordered\]@\{.*?^\$dst')
  if ($m.Success) {
    $body = @($m.Value -split "`r?`n" | Where-Object { "$_".Trim() -notmatch '^#' }) -join "`n"
    foreach ($e in (Get-Pairs $body)) { $all.Add($e) }
  }
  $m2 = [regex]::Match($text, '(?ms)\$outMap\s*=\s*\[ordered\]@\{(?<body>[^\r\n]*)\}')
  if ($m2.Success) { foreach ($e in (Get-Pairs $m2.Groups['body'].Value)) { $all.Add($e) } }
  $all
}

if (-not $Install) {
  $Install = Resolve-Subject @(
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'install.ps1'),
    (Join-Path $PSScriptRoot 'install.ps1'))
}
if (-not $InstallRoot) {
  $InstallRoot = if ($env:AGENTQ_INSTALL_DIR) { $env:AGENTQ_INSTALL_DIR } else { Join-Path $env:USERPROFILE '.copilot' }
}
if (-not $Install -or -not (Test-Path -LiteralPath $Install)) { Write-Host "SKIP install.ps1 not reachable (Install='$Install')"; Write-Host 'checked=0 drift=0'; exit 0 }
if (-not (Test-Path -LiteralPath $InstallRoot)) { Write-Host "SKIP install root absent: $InstallRoot"; Write-Host 'checked=0 drift=0'; exit 0 }

$psRoot = Split-Path -Parent $Install
$cfgKey = 'bin\agentq-config.json'

$entries = @(Get-MapEntries $Install)
if (-not $entries.Count) { Write-Host "FAIL could not parse the install map in $Install"; Write-Host 'checked=0 drift=1'; exit 1 }

$checked = 0; $drift = 0; $missing = 0; $skip = 0
foreach ($e in $entries) {
  $src = Join-Path $psRoot $e.Src
  if (-not (Test-Path -LiteralPath $src)) { Write-Host "SKIP  $($e.Src) (not in this checkout)"; $skip++; continue }
  if ("$($e.Dst)".ToLowerInvariant() -eq $cfgKey.ToLowerInvariant()) { Write-Host "SKIP  $($e.Dst) (merged by install.ps1, not copied)"; $skip++; continue }
  $dstPath = Join-Path $InstallRoot $e.Dst
  if (-not (Test-Path -LiteralPath $dstPath)) { Write-Host "MISSING $($e.Dst)"; $missing++; continue }
  $checked++
  $ha = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
  $hb = (Get-FileHash -LiteralPath $dstPath -Algorithm SHA256).Hash
  if ($ha -ne $hb) {
    $la = (Get-Item -LiteralPath $src).Length; $lb = (Get-Item -LiteralPath $dstPath).Length
    Write-Host ("DRIFT {0} (src {1}B {2} vs installed {3}B {4})" -f $e.Dst, $la, $ha.Substring(0, 8), $lb, $hb.Substring(0, 8)) -ForegroundColor Red
    $drift++
  }
}
Write-Host "checked=$checked drift=$drift"
if ($missing) { Write-Host "missing=$missing (reported, not a failure - the map grows before the install)" }
if ($skip) { Write-Host "skipped=$skip" }
if ($drift) {
  # ADVISORY by default. Several agents install on their own schedule on one machine, so a drift is a
  # real finding but must never block an unrelated land (measured 2026-11-29: the pool gate is the only
  # thing standing between a green slice and main). -Strict, or AGENTQ_INSTALL_DRIFT_STRICT=1, is what a
  # cron/CI caller sets.
  Write-Host 'install drift: the live tree is not this checkout' -ForegroundColor Red
  if ($Strict -or ($env:AGENTQ_INSTALL_DRIFT_STRICT -eq '1')) { exit 1 }
  Write-Host 'WARN install drift is ADVISORY in this context (-Strict or AGENTQ_INSTALL_DRIFT_STRICT=1 to fail)'
  exit 0
}
Write-Host 'the installed tree matches this checkout' -ForegroundColor Green
exit 0
