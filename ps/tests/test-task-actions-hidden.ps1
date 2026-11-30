# Guard against the recurring "scheduled task flashes a console window" defect (2026-11-30).
#
# A scheduled task whose ACTION launches a CONSOLE program (pwsh/powershell/cmd/node) DIRECTLY, under an
# InteractiveToken principal, opens a VISIBLE window on every tick and steals focus. The house rule is to
# route such an action through the hidden launcher (`wscript.exe "...\hidden-run.vbs" <exe> ...`, i.e.
# WScript.Shell.Run with window style 0), which every other task on this machine already does.
#
# This is a STATIC lint over the repo's own registrars (no machine state, no schedule needed), so it runs
# on CI. `\codai-track-mirror` shipped a bare `pwsh.exe` action and flashed a window every 15 min for days;
# `hidden-run.vbs`'s own header documents exactly why the Task Scheduler "Hidden" flag is NOT enough.
#
# A FILE that references the hidden launcher is treated as compliant: it may keep a bare `pwsh.exe` action
# as an ELSE fallback for when `hidden-run.vbs` is absent (both `install.ps1` and `track-tasks-mirror.ps1`
# do exactly that). The defect this guards is a registrar whose ONLY action is a bare console host.
#
# The detector must DISCRIMINATE: the mutation control below proves it matches a bare console action and
# does NOT match a wscript-hidden one. A lint that matches nothing is worse than none.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # ps\tests -> ps -> repo
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }

# A console host launched directly by a scheduled task action. wscript/cscript are NOT here (they are the
# hidden wrappers); a GUI is not here (it may show a window by design).
$consoleHosts = @('pwsh\.exe', 'pwsh', 'powershell\.exe', 'powershell', 'cmd\.exe', 'node\.exe')
$bare = 'New-ScheduledTaskAction[^\r\n]*-Execute\s+[''"](' + ($consoleHosts -join '|') + ')[''"]'

function Test-BareConsoleAction([string]$text) {
  foreach ($line in ($text -split "`r?`n")) {
    $t = $line.Trim()
    if ($t.StartsWith('#')) { continue }                 # a comment may name the anti-pattern
    if ($t -match 'hidden-run') { continue }             # wrapped -> the console host is the hidden child
    if ($t -match $bare) { return $t }
  }
  $null
}
# File-level rule: a file that USES the hidden launcher is compliant (its bare actions are documented
# else-fallbacks). Match the launcher USE - `wscript` or the `hidden-run.vbs` path - NOT the bare word
# `hidden-run`: a comment that merely NAMES it ("no hidden-run reference") must not clear a file, or the
# guard could be disarmed by its own documentation (the mutation probe proved exactly that).
function Test-FileRegistrar([string]$text) {
  if ($text -match 'wscript|hidden-run\.vbs') { return $null }
  Test-BareConsoleAction $text
}

# --- the scan over the repo's own scripts (exclude backups and this file) -----------------------------
$files = @(Get-ChildItem -Path (Join-Path $repo 'ps') -Recurse -Filter '*.ps1' -File -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -notlike '*.bak*' -and $_.FullName -ne $PSCommandPath })
Check 'scan found scripts to lint' ($files.Count -ge 5) "files=$($files.Count)"
$offenders = @()
foreach ($f in $files) {
  $hit = Test-FileRegistrar ([IO.File]::ReadAllText($f.FullName))
  if ($hit) { $offenders += ("{0}: {1}" -f $f.Name, $hit) }
}
Check 'no scheduled-task registrar uses ONLY a bare console host (use hidden-run.vbs)' ($offenders.Count -eq 0) ($offenders -join ' ;; ')

# --- mutation control: the detector must MATCH the bug and IGNORE the fix (here-strings, no escaping) -----
$sBarePwsh = @'
$a = New-ScheduledTaskAction -Execute 'pwsh.exe' -Argument '-File x.ps1'
'@
$sBareNode = @'
New-ScheduledTaskAction -Execute 'node.exe' -Argument 'y.mjs'
'@
$sHidden = @'
New-ScheduledTaskAction -Execute 'wscript.exe' -Argument '"E:\gh\vmui\scripts\hidden-run.vbs" "pwsh.exe" -File x.ps1'
'@
$sComment = @'
  # do not write: New-ScheduledTaskAction -Execute 'pwsh.exe'
'@
Check 'detector matches a bare pwsh.exe action' ([bool](Test-BareConsoleAction $sBarePwsh))
Check 'detector matches a bare node.exe action' ([bool](Test-BareConsoleAction $sBareNode))
Check 'detector ignores a wscript (hidden-run) action' ($null -eq (Test-BareConsoleAction $sHidden))
Check 'detector ignores a comment naming the anti-pattern' ($null -eq (Test-BareConsoleAction $sComment))
# file-level: a bare action with NO launcher reference IS a defect; the same text WITH one is not
Check 'a bare action alone is a defect' ([bool](Test-FileRegistrar $sBarePwsh))
Check 'a launcher reference clears the file' ($null -eq (Test-FileRegistrar ($sBarePwsh + "`n" + $sHidden)))

# --- and the known-good real files must be clean (a named regression anchor) -------------------------------
foreach ($rel in 'ps\bin\track-tasks-mirror.ps1', 'ps\bin\agentq-sync.ps1') {
  $p = Join-Path $repo $rel
  if (Test-Path -LiteralPath $p) {
    Check ("clean: " + $rel) ($null -eq (Test-FileRegistrar ([IO.File]::ReadAllText($p))))
  }
}

if ($fails) { Write-Host "$fails FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
