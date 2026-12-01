<#
.SYNOPSIS
  Weekly report of the Stop hook's own activity: which KINDS of block actually fire,
  how often the runaway guard yielded, and the top patterns behind them.

.DESCRIPTION
  Reads ~/.codai/stop-state/{blocked,yielded}.jsonl, both one JSON object per line,
  written best-effort by no-permission-stop.ps1 (2026-12-01). A block line is
  { ts, session, kind, pattern, streak, tail }; a yield line is { ts, session, why,
  kind, streak, tail }. The report answers the only question that matters about a
  Stop hook: is it catching real stalls, or is it noise? A kind with high blocks and
  high yields next to bare "continua" replies (see the shell transcript) is noise.

  --Prune (opt-in, used by the scheduled task) also deletes the per-session state
  files (<session>.txt and .txt.progress) older than -KeepDays: measured 2026-12-01
  the folder held ~2 000 such pairs and grows one pair per session forever. Never
  touches blocked.jsonl / yielded.jsonl / the report files.

  Run: pwsh -NoProfile -File stop-report.ps1 [-Days 7] [-Out <path>] [-Prune]
#>
[CmdletBinding()]
param(
    [int]$Days = 7,
    [string]$Out,
    [switch]$Prune,
    [int]$KeepDays = 30,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$stateDir = if ($env:CODAI_STOP_STATE_DIR) { $env:CODAI_STOP_STATE_DIR } else { Join-Path $HOME '.codai\stop-state' }
$since = (Get-Date).ToUniversalTime().AddDays(-1 * [Math]::Max(1, $Days))

function Read-Jsonl([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($line in [IO.File]::ReadLines($Path)) {
        if (-not $line.Trim()) { continue }
        try {
            $o = $line | ConvertFrom-Json
            if ($o -and $o.ts) {
                $t = [DateTime]::MinValue
                [void][DateTime]::TryParse("$($o.ts)", [ref]$t)
                if ($t -and $t.ToUniversalTime() -ge $since) { $rows.Add($o) }
            }
        }
        catch { }
    }
    return $rows
}

$blocked = Read-Jsonl (Join-Path $stateDir 'blocked.jsonl')
$yielded = Read-Jsonl (Join-Path $stateDir 'yielded.jsonl')

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine("# Stop-hook report - last $Days day(s)")
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Generated: $((Get-Date).ToUniversalTime().ToString('u'))Z")
[void]$sb.AppendLine("State dir: $stateDir")
[void]$sb.AppendLine('')
[void]$sb.AppendLine("Blocks: $($blocked.Count)   Yields: $($yielded.Count)")

$total = $blocked.Count + $yielded.Count
$yieldRate = if ($total -gt 0) { [Math]::Round(100.0 * $yielded.Count / $total, 1) } else { 0 }
[void]$sb.AppendLine("Yield rate (gave up / all decisions): $yieldRate %")
[void]$sb.AppendLine('')

function Add-Group([string]$Title, [object[]]$Rows) {
    [void]$sb.AppendLine("## $Title")
    if (-not $Rows.Count) { [void]$sb.AppendLine('_(none)_'); [void]$sb.AppendLine(''); return }
    $byKind = $Rows | Group-Object kind | Sort-Object Count -Descending
    [void]$sb.AppendLine('| kind | count |')
    [void]$sb.AppendLine('|---|---|')
    foreach ($g in $byKind) { [void]$sb.AppendLine("| $($g.Name) | $($g.Count) |") }
    [void]$sb.AppendLine('')
}

Add-Group 'Blocks by kind' $blocked
Add-Group 'Yields by kind' $yielded

if ($blocked.Count) {
    [void]$sb.AppendLine('## Top block patterns')
    $blocked | Group-Object pattern | Sort-Object Count -Descending | Select-Object -First 12 | ForEach-Object {
        $p = if ($_.Name) { $_.Name } else { '(none)' }
        [void]$sb.AppendLine("- [$($_.Count)] $p")
    }
    [void]$sb.AppendLine('')
}

# Litter: per-session state pairs are never removed by the hook itself.
$sessionFiles = @(Get-ChildItem $stateDir -File -Filter '*.txt' -ErrorAction SilentlyContinue) +
@(Get-ChildItem $stateDir -File -Filter '*.txt.progress' -ErrorAction SilentlyContinue)
[void]$sb.AppendLine("Session state files present: $($sessionFiles.Count)")

$pruned = 0
if ($Prune) {
    $cut = (Get-Date).AddDays(-1 * [Math]::Max(1, $KeepDays))
    foreach ($f in $sessionFiles) {
        if ($f.LastWriteTime -lt $cut) {
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $pruned++ } catch { }
        }
    }
    [void]$sb.AppendLine("Pruned (>$KeepDays days): $pruned")
}
[void]$sb.AppendLine('')

$errFile = Join-Path $stateDir 'classifier-load-error.txt'
if (Test-Path -LiteralPath $errFile) {
    $errLines = @(Get-Content $errFile -ErrorAction SilentlyContinue)
    [void]$sb.AppendLine("## Classifier load errors: $($errLines.Count) (the hook failed OPEN that many times)")
    foreach ($l in ($errLines | Select-Object -Last 5)) { [void]$sb.AppendLine("- $l") }
    [void]$sb.AppendLine('')
}

$text = $sb.ToString()
if (-not $Out) { $Out = Join-Path $stateDir ("report-{0}.md" -f (Get-Date -Format 'yyyy-MM-dd')) }
New-Item -ItemType Directory -Force -Path (Split-Path $Out -Parent) | Out-Null
[IO.File]::WriteAllText($Out, $text, [Text.UTF8Encoding]::new($false))
if (-not $Quiet) { Write-Output $text; Write-Host "Report: $Out" -ForegroundColor Cyan }
