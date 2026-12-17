# Console-flash report: renders the catcher's log as human lines that NAME the culprit.
#   pwsh -NoProfile -File console-flash-report.ps1 [-Last 15] [-WindowsOnly]
# ALWAYS prints the raw per-kind inventory first: on 2026-12-16 a tail-only filter reported
# "no event" while the log carried the event - count the raw text, then parse it.
[CmdletBinding()]
param(
    [int]$Last = 15,
    [string]$LogPath = (Join-Path $PSScriptRoot 'console-flash-catch.jsonl'),
    [switch]$WindowsOnly
)
$ErrorActionPreference = 'Continue'
if (-not (Test-Path $LogPath)) { 'no catch log yet: ' + $LogPath; exit 0 }
$raw = Get-Content $LogPath -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*\{' }
if (-not $raw) { 'log empty: ' + $LogPath; exit 0 }
$kinds = @{}
foreach ($l in $raw) { if ($l -match '"kind":"([A-Za-z]+)"') { $k = $matches[1]; if ($kinds.ContainsKey($k)) { $kinds[$k]++ } else { $kinds[$k] = 1 } } }
'log : ' + $LogPath + '  (' + (Get-Item $LogPath).Length + ' B, ' + $raw.Count + ' lines)'
'kinds: ' + (($kinds.Keys | Sort-Object | ForEach-Object { "$_=$($kinds[$_])" }) -join '  ')
''
$events = @()
foreach ($l in $raw) {
    try { $j = $l | ConvertFrom-Json } catch { continue }
    if ($WindowsOnly -and $j.kind -notin 'WINDOW', 'SWEEP') { continue }
    $events += $j
}
foreach ($j in ($events | Select-Object -Last $Last)) {
    $t = "$($j.ts)"; if ($t.Length -gt 19) { $t = $t.Substring(0, 19) }
    if ($j.kind -in 'start', 'stop') { "[$t] $($j.kind) pid=$($j.pid)" + $(if ($j.ver) { " ver=$($j.ver)" }); continue }
    $title = "$($j.title)"; if ($title.Length -gt 55) { $title = $title.Substring(0, 55) }
    "[$t] $($j.kind) $($j.class) pid=$($j.pid) $($j.state) '$title'"
    if ($j.ownerChain) { '    culprit: ' + $j.ownerChain + '  src=' + $j.ownerSrc } else { '    culprit: ' + $j.owner }
    $oc = "$($j.ownerCmd)"; if ($oc.Length -gt 150) { $oc = $oc.Substring(0, 150) }
    if ($oc) { '    cmd    : ' + $oc }
    if ($j.children) {
        foreach ($c in @($j.children | Select-Object -First 3)) {
            $cc = "$($c.cmd)"; if ($cc.Length -gt 130) { $cc = $cc.Substring(0, 130) }
            '    child  : ' + $c.name + ':' + $c.pid + ' :: ' + $cc
        }
    }
    $sus = @($j.near | Where-Object { "$($_.src)" -eq 'other' } | Select-Object -First 3)
    foreach ($e in $sus) {
        $ec = "$($e.cmd)"; if ($ec.Length -gt 130) { $ec = $ec.Substring(0, 130) }
        '    suspect: ' + $e.name + ':' + $e.pid + ' <- ' + $e.chain + ' :: ' + $ec
    }
}
