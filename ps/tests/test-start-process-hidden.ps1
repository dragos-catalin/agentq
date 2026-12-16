# Guard against the recurring "a script spawns a console program in a NEW VISIBLE window" defect
# (2026-12-16). Measured A/B on this machine, from a VS Code agent terminal (a ConPTY):
#   Start-Process pwsh                        -> 1 NEW VISIBLE WindowsTerminal window
#   Start-Process pwsh -WindowStyle Hidden    -> 0
#   Start-Process pwsh -NoNewWindow           -> 0
#   Start-Process pwsh -RedirectStandardOutput/-Error ...  -> STILL A WINDOW
#   Start-Process cmd /c ...                  -> A WINDOW;   & pwsh ... (direct call) -> 0
# Start-Process defaults to ShellExecute, which does NOT inherit the caller's console; Windows gives a
# console child a NEW console, the default terminal (Windows Terminal) SHOWS it, and the redirect form -
# exactly what a script reaches for to "run in background and capture output" - does NOT prevent it.
#
# The runtime guard (ps\hooks\guard-tooluse.ps1, rule "startproc-hide") refuses the same class in agent
# TOOL commands, but it never sees a Start-Process written INSIDE a script - that blind spot is what this
# suite closes. It is a STATIC lint over the repo's own scripts (no machine state): it joins backtick
# continuations, skips comment lines, and flags a Start-Process of a console host with no suppression on
# the same statement.
#
# The detector must DISCRIMINATE: the mutation control below proves it MATCHES a bare `Start-Process pwsh
# ...` (both the positional and the -FilePath form), ACCEPTS -WindowStyle Hidden / -NoNewWindow /
# CreateNoWindow / a hidden splat, SKIPS an unresolvable variable target (the same rule the runtime guard
# uses), IGNORES a comment that names the anti-pattern, and HONORS the `console-visible-ok:` marker. A
# lint that matches nothing is worse than none.
#
# FIXING an offender: add `-WindowStyle Hidden` (fire-and-forget / capture-output) or `-NoNewWindow`
# (the child must attach to the caller's - possibly hidden - console and you wait on it). Only when a
# visible console is genuinely REQUIRED, put a comment marker on the same line or the line above:
#   # console-visible-ok: <why a real console is needed here>
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # ps\tests -> ps -> repo
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }

# Console hosts whose Start-Process opens a NEW VISIBLE window from a no-console (or hidden-console)
# parent. wscript/cscript are NOT here (they are the hidden wrappers); a GUI is not here (it may show a
# window by design) - `Start-Process notepad` stays allowed, like the runtime guard allows it.
$consoleHosts = @('pwsh', 'powershell', 'cmd', 'node', 'python', 'python3', 'py', 'wsl', 'bash', 'git', 'npm', 'npx', 'pnpm', 'yarn', 'gcloud', 'gsutil', 'conhost', 'openconsole')

# Strip a trailing comment (a '#' OUTSIDE quotes ends the code on that line). Without this, a comment
# that merely NAMES the fix ("TODO add -WindowStyle Hidden") would disarm the lint.
function Remove-TrailingComment([string]$line) {
  $inSingle = $false; $inDouble = $false
  for ($i = 0; $i -lt $line.Length; $i++) {
    $c = $line[$i]
    if ($inSingle) { if ($c -eq "'") { $inSingle = $false }; continue }
    if ($inDouble) { if ($c -eq '`') { $i++; continue }; if ($c -eq '"') { $inDouble = $false }; continue }
    if ($c -eq "'") { $inSingle = $true; continue }
    if ($c -eq '"') { $inDouble = $true; continue }
    if ($c -eq '#') { return $line.Substring(0, $i) }
  }
  $line
}

# The suppression set (mirrors the runtime guard): -WindowStyle Hidden in any quoting/separator form
# (including a splat hash literal `@{ WindowStyle = 'Hidden' }`), -NoNewWindow, or CreateNoWindow.
function Test-HiddenMarkerText([string]$text) {
  ($text -match '(?i)\bWindowStyle\b\s*[:=]?\s*[''"]?Hidden') -or ($text -match '(?i)\bNoNewWindow\b') -or ($text -match '(?i)\bCreateNoWindow\b')
}

# File-level: variables assigned a hashtable that hides the window, so `Start-Process @p` is compliant
# (the splat/assignment form of a hidden WindowStyle). A splat variable with no such assignment stays
# unresolvable and its statement is SKIPPED, exactly like a `$var` target.
function Get-HiddenSplatNames([string]$text) {
  $names = @{}
  foreach ($m in [regex]::Matches($text, '(?is)\$([A-Za-z_][A-Za-z0-9_]*)\s*=\s*@\{[^}]*\bWindowStyle\b\s*[:=]?\s*[''"]?Hidden')) {
    $names[$m.Groups[1].Value.ToLowerInvariant()] = $true
  }
  $names
}

# Mirror of the runtime guard's candidate extraction (Test-VisibleConsoleSpawn in guard-tooluse.ps1):
# merge quoted chunks, then the first non-option token and any -FilePath value are the launch targets a
# static scan can see. `$var` / `%var%` targets are NOBODY's guess - the caller skips them.
function Get-SpawnCandidate([string]$rest) {
  $toks = @($rest.Trim() -split '\s+' | Where-Object { $_ -ne '' })
  $merged = @()
  for ($i = 0; $i -lt $toks.Count; $i++) {
    $tok = $toks[$i]
    if ($tok.Length -ge 1 -and $tok[0] -eq '"' -and $tok.IndexOf('"', 1) -lt 0) {
      $j = $i + 1
      while ($j -lt $toks.Count -and $toks[$j].IndexOf('"') -lt 0) { $tok += ' ' + $toks[$j]; $j++ }
      if ($j -lt $toks.Count) { $tok += ' ' + $toks[$j]; $i = $j }
    }
    $merged += $tok
  }
  $cand = @()
  if ($merged.Count -ge 1 -and $merged[0] -notmatch '^-') { $cand += $merged[0] }
  for ($i = 0; $i -lt $merged.Count - 1; $i++) { if ($merged[$i] -match '^-FilePath$') { $cand += $merged[$i + 1] } }
  , $cand
}

# Judge ONE logical line (backtick continuations already joined). Returns the offending statement text,
# or $null when the line is compliant / not a match / unresolvable.
function Test-LogicalLine([string]$logical, [hashtable]$hiddenSplats) {
  $t = $logical.Trim()
  if (-not $t -or $t.StartsWith('#')) { return $null }        # a comment may name the anti-pattern
  $code = Remove-TrailingComment $logical
  if (-not $code.Trim()) { return $null }
  if (Test-HiddenMarkerText $code) { return $null }           # already hidden on the SAME statement
  foreach ($m in [regex]::Matches($code, '(?i)\b(?:Start-Process|saps)\b')) {
    # A splat proven hidden anywhere in the statement clears it before any target guessing.
    foreach ($sp in [regex]::Matches($code, '@([A-Za-z_][A-Za-z0-9_]*)')) {
      if ($hiddenSplats.ContainsKey($sp.Groups[1].Value.ToLowerInvariant())) { return $null }
    }
    # Bounds mirror the guard's `[^;|&]{1,300}`: candidate tokens do not cross a statement separator.
    $rest = $code.Substring($m.Index + $m.Length)
    $cut = $rest.IndexOfAny([char[]]@(';', '|', '&'))
    if ($cut -ge 0) { $rest = $rest.Substring(0, $cut) }
    foreach ($tok in (Get-SpawnCandidate $rest)) {
      if (-not $tok) { continue }
      $leaf = $tok.Trim([char]39, [char]34)
      if (-not $leaf -or $leaf[0] -eq '$' -or $leaf[0] -eq '%' -or $leaf[0] -eq '@') { continue }   # unresolvable
      $leaf = ($leaf -replace '[\\/]+$', '')
      $seg = @($leaf -split '[\\/]')
      $leaf = $seg[$seg.Count - 1] -replace '(?i)\.(exe|cmd|bat)$', ''
      if ($consoleHosts -contains $leaf.ToLowerInvariant()) { return $code.Trim() }
    }
  }
  $null
}

# Judge a WHOLE FILE. Continuations are joined first (a wrapped Start-Process is still one statement);
# the `console-visible-ok:` marker is honoured on the statement's own physical lines or the line above.
function Test-FileStartProcess([string]$text) {
  $hiddenSplats = Get-HiddenSplatNames $text
  $lines = $text -split "\r?\n"
  $start = -1
  $cur = ''
  for ($i = 0; $i -lt $lines.Count; $i++) {
    $l = $lines[$i]
    if ($start -lt 0) { $start = $i }
    $cur += $l.TrimEnd() -replace '`$', ''
    if ($l.TrimEnd().EndsWith('`')) { $cur += ' '; continue }   # continuation: join the next line
    $marker = $false
    $from = [Math]::Max(0, $start - 1)
    for ($k = $from; $k -le $i; $k++) { if ($lines[$k] -match 'console-visible-ok:\s*\S') { $marker = $true; break } }
    if (-not $marker) {
      $hit = Test-LogicalLine $cur $hiddenSplats
      if ($hit) { return @{ Line = $start + 1; Text = $hit } }
    }
    $cur = ''; $start = -1
  }
  $null
}

# --- the scan over the repo's own scripts (exclude backups, this file, and the blocking guard's fixture file) --
# test-guard-v2.ps1 is excluded because it FEEDS deliberate bare `Start-Process pwsh ...` strings to the
# runtime guard as BLOCK fixtures (the guard must refuse them); they are data, and the suite never
# executes a spawn from them. Do not add further exclusions: fix the real code or add the marker.
$excludedFixture = Join-Path $repo 'ps\tests\test-guard-v2.ps1'
$files = @(Get-ChildItem -Path (Join-Path $repo 'ps') -Recurse -Filter '*.ps1' -File -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -notlike '*.bak*' -and $_.FullName -ne $PSCommandPath -and $_.FullName -ne $excludedFixture })
Check 'scan found scripts to lint' ($files.Count -ge 50) "files=$($files.Count)"
$offenders = @()
foreach ($f in $files) {
  $hit = Test-FileStartProcess ([IO.File]::ReadAllText($f.FullName))
  if ($hit) { $offenders += ("{0}:{1}: {2}" -f $f.FullName.Substring($repo.Length + 1), $hit.Line, $hit.Text) }
}
Check 'no script Start-Processes a console host without -WindowStyle Hidden / -NoNewWindow' ($offenders.Count -eq 0) ($offenders -join " ;; ")

# --- mutation control: the detector must MATCH the bug and ACCEPT the fix (plain strings, no escaping) ---
$sBare = 'Start-Process pwsh -NoProfile -Command "x"'
$sBareFile = 'Start-Process -FilePath "pwsh.exe" -ArgumentList @("-NoProfile")'
$sBareQuotedPath = 'Start-Process -FilePath "C:\Program Files\PowerShell\7\pwsh.exe" -ArgumentList "-NoProfile"'
$sBareCmd = 'Start-Process cmd -ArgumentList @("/c","echo hi")'
$sNode = 'Start-Process node -ArgumentList @("y.mjs")'
$sHidden = 'Start-Process pwsh -WindowStyle Hidden -ArgumentList @("-NoProfile","-Command","x")'
$sHiddenColon = 'Start-Process pwsh -WindowStyle:Hidden -Command "x"'
$sNoNewWindow = "Start-Process -FilePath 'pwsh' -ArgumentList `$argv -Wait -PassThru -NoNewWindow"
$sNoNewWindowPos = "`$p = Start-Process pwsh -ArgumentList `$argv -Wait -PassThru -NoNewWindow"
$sWrapped = 'Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @("-File", $up, "-Once") -WindowStyle Hidden'
$sComment = '  # do not write: Start-Process pwsh -Command x'
$sVar = 'Start-Process $exe -ArgumentList x'
$sGui = 'Start-Process notepad'
$sSplatDecl = "`$sp = @{ WindowStyle = 'Hidden' }`nStart-Process @sp -ArgumentList 1"
$sSplatPlain = "`$sp = @{ }`nStart-Process @sp -ArgumentList 1"
$sTrailingFixComment = 'Start-Process pwsh -Command x  # TODO add -WindowStyle Hidden'
$sMarker = "# console-visible-ok: the interactive mint reads from a real console`nStart-Process pwsh -Command x"
$sMarkerSameLine = 'Start-Process pwsh -Command x  # console-visible-ok: the GUI needs a real console'
$sMarkerEmpty = "# console-visible-ok:`nStart-Process pwsh -Command x"
Check 'detector matches a bare pwsh spawn' ([bool](Test-FileStartProcess $sBare))
Check 'detector matches the -FilePath form' ([bool](Test-FileStartProcess $sBareFile))
Check 'detector matches a quoted full path to a console host' ([bool](Test-FileStartProcess $sBareQuotedPath))
Check 'detector matches a bare cmd spawn' ([bool](Test-FileStartProcess $sBareCmd))
Check 'detector matches a bare node spawn' ([bool](Test-FileStartProcess $sNode))
Check 'detector accepts -WindowStyle Hidden' ($null -eq (Test-FileStartProcess $sHidden))
Check 'detector accepts -WindowStyle:Hidden' ($null -eq (Test-FileStartProcess $sHiddenColon))
Check 'detector accepts -NoNewWindow (named -FilePath form)' ($null -eq (Test-FileStartProcess $sNoNewWindow))
Check 'detector accepts -NoNewWindow (positional form)' ($null -eq (Test-FileStartProcess $sNoNewWindowPos))
Check 'detector accepts a hidden WindowsStyle behind a redirect form' ($null -eq (Test-FileStartProcess $sWrapped))
Check 'detector ignores a comment naming the anti-pattern' ($null -eq (Test-FileStartProcess $sComment))
Check 'detector skips an unresolvable variable target' ($null -eq (Test-FileStartProcess $sVar))
Check 'detector allows a GUI target (notepad)' ($null -eq (Test-FileStartProcess $sGui))
Check 'detector accepts a splat whose hashtable hides the window' ($null -eq (Test-FileStartProcess $sSplatDecl))
Check 'detector skips a splat with no hidden WindowStyle' ($null -eq (Test-FileStartProcess $sSplatPlain))
Check 'detector is not disarmed by a trailing fix comment' ([bool](Test-FileStartProcess $sTrailingFixComment))
Check 'detector honors console-visible-ok: on the line above' ($null -eq (Test-FileStartProcess $sMarker))
Check 'detector honors console-visible-ok: on the same line' ($null -eq (Test-FileStartProcess $sMarkerSameLine))
Check 'an empty console-visible-ok: reason does not exempt' ([bool](Test-FileStartProcess $sMarkerEmpty))
# exact A/B on the SAME statement text: the marker is the only difference between flagged and exempt
$sAbBody = "Start-Process -FilePath 'pwsh' -ArgumentList `$argv -Wait -PassThru"
$sAbMarked = "# console-visible-ok: the owner's typed-YES mint reads from a real console`n" + $sAbBody
Check 'the marker alone flips the same statement from flagged to exempt' (([bool](Test-FileStartProcess $sAbBody)) -and ($null -eq (Test-FileStartProcess $sAbMarked)))
# a wrapped (backtick-continued) spawn is still ONE statement - the suppression on the next line counts
$sJoined = "Start-Process -FilePath 'pwsh' -ArgumentList `$argv ``" + "`n  -WindowStyle Hidden -Wait -PassThru"
Check 'detector joins backtick continuations before judging' ($null -eq (Test-FileStartProcess $sJoined))

# --- and the deliberate case kept visible on purpose must STAY visible, with its marker --------------------
$approve = Join-Path $repo 'ps\bin\agentq-approve-gui.ps1'
if (Test-Path -LiteralPath $approve) {
  $t = [IO.File]::ReadAllText($approve)
  Check 'agentq-approve-gui.ps1 names a console-visible-ok reason' ($t -match 'console-visible-ok:\s*\S')
  Check 'agentq-approve-gui.ps1 auto path stays hidden' ($t -match 'Start-Process[^\r\n]*-NoNewWindow')
}

if ($fails) { Write-Host "$fails FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
