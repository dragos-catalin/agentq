# Static scan for the console-flash class across every repo on this machine (report by default;
# -Fail exits 1). The per-repo gates (codai, agentq) cover their own trees; this is the machine-wide
# net for the repos that have no gate yet - it only REPORTS, it never blocks anything. Scheduled
# every 6 h by register-console-flash-tasks.ps1.
#
#   pwsh -NoProfile -File scan-console-spawns.ps1 [-Roots E:\gh] [-Fail] [-Out <file>]
#
# Detection: a logical line (backtick continuations joined) that mentions Start-Process BEFORE a
# console host name, without -WindowStyle Hidden / -NoNewWindow / CreateNoWindow / the
# 'console-visible-ok' marker. Comments, *.bak*, and the usual excluded directories are skipped.
# This is a REPORT-grade heuristic (unlike the per-repo gates, which are exact and mutation-tested):
# it errs toward listing a line rather than missing one.
[CmdletBinding()]
param(
    [string[]]$Roots = @('E:\gh'),
    [switch]$Fail,
    [string]$Out = (Join-Path $PSScriptRoot 'console-spawn-scan.txt')
)
$ErrorActionPreference = 'Continue'
$console = 'pwsh','powershell','cmd','node','python','python3','py','wsl','bash','git','npm','npx','pnpm','yarn','gcloud','gsutil','conhost','OpenConsole'
$rx = '(?i)start-process\b[^\r\n]{0,200}?\b(' + ($console -join '|') + ')'
$skip = @('\node_modules\', '\.git\', '\.wt\', '\.copilot-tmp\', '\.scratch\', '\.husky\', '\.venv\', '\dist\', '\out\', '\build\')
$offenders = @()
$scanned = 0

# Pruned walk: a plain -Recurse descends into every node_modules under E:\gh (measured: minutes of
# disk walk, most of it irrelevant). The leaf check prunes DURING traversal, so the scan stays ~1 min.
function Get-Ps1Pruned([string]$dir, [System.Collections.Generic.List[string]]$list) {
    if ($list.Count -gt 30000) { return }
    try {
        foreach ($d in [IO.Directory]::GetDirectories($dir)) {
            $leaf = [IO.Path]::GetFileName($d)
            # dot-directories are clones/backups/scratch (measured: .clones + .aq-approvals alone were
            # 281 of the first run's 282 findings and ate the file cap before the real repos) - a repo
            # tree never starts its directories with a dot except .git/.husky, both pruned here too.
            if ($leaf.StartsWith('.')) { continue }
            if ($leaf -in 'node_modules', 'dist', 'out', 'build', 'target') { continue }
            Get-Ps1Pruned $d $list
        }
        foreach ($f in [IO.Directory]::GetFiles($dir, '*.ps1')) { $list.Add($f) }
    } catch { }
}

foreach ($root in $Roots) {
    if (-not (Test-Path -LiteralPath $root)) { continue }
    $files = New-Object System.Collections.Generic.List[string]
    Get-Ps1Pruned $root $files
    foreach ($p in $files) {
        $skipIt = $false
        foreach ($s in $skip) { if ($p.Contains($s)) { $skipIt = $true; break } }
        if ($skipIt) { continue }
        if ([IO.Path]::GetFileName($p) -like '*.bak*') { continue }
        try { if ((Get-Item -LiteralPath $p).Length -gt 2MB) { continue } } catch { continue }
        $text = $null
        try { $text = [IO.File]::ReadAllText($p) } catch { continue }
        $scanned++
        $joined = [regex]::Replace($text, '(\r?\n)[ \t]*`', ' ')
        $ln = 0
        $prev = ''
        foreach ($line in ([regex]::Split($joined, '\r?\n'))) {
            $ln++
            $cur = $line
            $t = $line.Trim()
            if ($t.Length -lt 16) { $prev = $cur; continue }
            if ($t.StartsWith('#')) { $prev = $cur; continue }
            if ($t -notmatch $rx) { $prev = $cur; continue }
            if ($line -match '(?i)WindowStyle\s*[:=]?\s*.{0,12}Hidden|NoNewWindow|CreateNoWindow|console-visible-ok') { $prev = $cur; continue }
            # the house convention allows the marker on the line ABOVE the statement too
            if ($prev -match 'console-visible-ok') { $prev = $cur; continue }
            # a 'Start-Process ...' INSIDE a quoted literal is a test fixture / a doc string, not a
            # spawn. Per occurrence: an ODD number of quote characters before it means it is inside a
            # literal (measured 2026-12-17: the earlier preceding-char test missed fixtures whose key
            # itself contains 'start-process', and doc lines inside single quotes).
            $flag = $false
            foreach ($mm in [regex]::Matches($line, $rx)) {
                $before = $line.Substring(0, $mm.Index)
                $oddS = ((([regex]::Matches($before, [regex]::Escape("'"))).Count % 2) -eq 1)
                $oddD = ((([regex]::Matches($before, [regex]::Escape('"'))).Count % 2) -eq 1)
                if (-not ($oddS -or $oddD)) { $flag = $true; break }
            }
            if (-not $flag) { $prev = $cur; continue }
            $rel = $p
            if ($rel.StartsWith($root + '\')) { $rel = $rel.Substring($root.Length + 1) }
            $offenders += ('{0}:{1}: {2}' -f $rel, $ln, $t.Substring(0, [Math]::Min(150, $t.Length)))
            $prev = $cur
        }
    }
}
$head = 'console-spawn scan ' + (Get-Date -Format o) + '  roots=' + ($Roots -join ',') + '  files=' + $scanned + '  offenders=' + $offenders.Count
if ($Out) {
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add($head)
        $byRepo = @{}
        foreach ($o in $offenders) {
            $seg = $o
            $i = $o.IndexOf('\')
            if ($i -gt 0) { $seg = $o.Substring(0, $i) }
            if (-not $byRepo.ContainsKey($seg)) { $byRepo[$seg] = 0 }
            $byRepo[$seg]++
        }
        $lines.Add('by repo: ' + (($byRepo.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '  '))
        foreach ($o in $offenders) { $lines.Add($o) }
        $lines | Out-File -LiteralPath $Out -Encoding utf8
    } catch { }
}
Write-Output $head
$sum = @{}
foreach ($o in $offenders) {
    $seg = $o
    $i = $o.IndexOf('\')
    if ($i -gt 0) { $seg = $o.Substring(0, $i) }
    if (-not $sum.ContainsKey($seg)) { $sum[$seg] = 0 }
    $sum[$seg]++
}
Write-Output ('by repo: ' + (($sum.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '  '))
$offenders | Select-Object -First 25 | ForEach-Object { Write-Output ('  ' + $_) }
if ($offenders.Count -gt 25) { Write-Output ('  ... ' + ($offenders.Count - 25) + ' more in ' + $Out) }
if ($Fail -and $offenders.Count -gt 0) { exit 1 }
exit 0
