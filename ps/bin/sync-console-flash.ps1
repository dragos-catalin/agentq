# Keep the LIVE console-flash helpers identical to the repo copy (task every 6 h).
#
# The catcher has been revised many times in two days; without this, the machine keeps running an
# older byte-copy than the repo (the exact drift that made a fix 'landed' but not live). Copies only
# when the tree copy parses, carries the expected marker, and is not being written right now
# (mtime older than 60 s); restarts the catcher only when a file actually changed.
#
#   pwsh -NoProfile -File sync-console-flash.ps1 [-Repo E:\gh\agentq] [-WhatIf]
[CmdletBinding()]
param(
    [string]$Repo = 'E:\gh\agentq',
    [switch]$WhatIf
)
$ErrorActionPreference = 'Continue'
$bin = $PSScriptRoot
$names = 'console-flash-catcher.ps1', 'console-flash-record.ps1'
$changed = @()
foreach ($n in $names) {
    $src = Join-Path $Repo ('ps\bin\' + $n)
    $dst = Join-Path $bin $n
    if (-not (Test-Path -LiteralPath $src)) { continue }
    if ((Get-Item -LiteralPath $src).LastWriteTime -gt (Get-Date).AddSeconds(-60)) { continue }
    $t = $null
    try { $t = [IO.File]::ReadAllText($src) } catch { continue }
    if ($n -match 'catcher' -and $t -notmatch 'FlashCatcher') { continue }
    if ($n -match 'record' -and $t -notmatch 'Record runner') { continue }
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseFile($src, [ref]$null, [ref]$errs) | Out-Null
    if (@($errs).Count) { continue }
    if (Test-Path -LiteralPath $dst) {
        if ((Get-FileHash $src).Hash -eq (Get-FileHash $dst).Hash) { continue }
    }
    $changed += $n
    if (-not $WhatIf) { [IO.File]::WriteAllBytes($dst, [IO.File]::ReadAllBytes($src)) }
}
if ($changed.Count -gt 0 -and -not $WhatIf) {
    foreach ($p in (Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue)) {
        if ("$($p.CommandLine)" -match '[\\/]console-flash-catcher\.ps1') {
            try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
        }
    }
    Remove-Item -LiteralPath (Join-Path $bin 'console-flash-catcher.hb') -Force -ErrorAction SilentlyContinue
    & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $bin 'ensure-console-flash-catcher.ps1') | Out-Null
}
Write-Output ('sync-console-flash: changed=' + $(if ($changed.Count) { $changed -join ',' } else { '(none)' }) + $(if ($WhatIf) { ' [whatif]' } else { '' }))
exit 0
