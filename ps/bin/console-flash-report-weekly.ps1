# Weekly console-flash report (task entry point, every Sunday 04:20, hidden).
# Runs the catcher's report over the last 300 events and writes ONE dated file next to the log, so
# the fleet can see what flashed and what was hidden without trawling the jsonl by hand.
#   pwsh -NoProfile -File console-flash-report-weekly.ps1
$ErrorActionPreference = 'Continue'
$bin = $PSScriptRoot
$report = Join-Path $bin 'console-flash-report.ps1'
$log = Join-Path $bin 'console-flash-catch.jsonl'
$out = Join-Path $bin ('console-flash-report-' + (Get-Date -Format 'yyyyMMdd') + '.txt')
try {
    $lines = & pwsh -NoProfile -ExecutionPolicy Bypass -File $report -Last 300 -LogPath $log 2>&1
    $head = @(
        ('console-flash weekly report ' + (Get-Date -Format o)),
        ('log: ' + $log + '  (' + $(if (Test-Path -LiteralPath $log) { (Get-Item -LiteralPath $log).Length } else { 0 }) + ' B)'),
        ''
    )
    ($head + @($lines)) | Out-File -LiteralPath $out -Encoding utf8
} catch {
    ('report failed: ' + $_.Exception.Message) | Out-File -LiteralPath $out -Encoding utf8
}
exit 0
