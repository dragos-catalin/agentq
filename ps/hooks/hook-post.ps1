<#
  hook-post.ps1 - the ONE postToolUse hook (2026-12-05). Registered through hookc-post.exe, which serves it
  from a resident server (pipe codai-hookc-post) and falls back to `powershell.exe -File hook-post.ps1`.

  Why it exists: codai-hooks.json used to register THREE postToolUse entries, each a fresh powershell.exe
  on EVERY tool call - measured 2026-12-05 under load: big-output-nudge 1.0-2.1 s, post-create-format
  1.2-1.5 s, post-edit-verify 2.6-10.9 s, i.e. 4-14 s added to every call although nearly every call was
  one all three exit on at once. The client (hookc4.c, post mode) now drops those calls before any
  PowerShell runs; this dispatcher runs the remaining ones IN-PROCESS and merges what they report.

  The children are unchanged scripts that still work standalone. Each one is handed the payload two ways:
  [Console]::In (big-output-nudge, post-create-format) and $global:CodaiHookPayload (post-edit-verify,
  which otherwise reads the OS stdin - already consumed here on the fallback path). A post hook only
  reports, it never blocks: every failure is swallowed and the exit code is always 0.
  PS 5.1 compatible, ASCII only.
#>
$ErrorActionPreference = 'Continue'
$realOut = [Console]::Out
$realErr = [Console]::Error
$raw = ''
try { $raw = [Console]::In.ReadToEnd() } catch { }
if (-not $raw) { exit 0 }

# The children named literally, in order: the integrity and reachability suites read them from here.
$children = @('big-output-nudge.ps1', 'post-create-format.ps1', 'post-edit-verify.ps1')

function Invoke-PostChild([string]$Name) {
  $path = Join-Path $PSScriptRoot $Name
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  $errW = [IO.StringWriter]::new()
  [Console]::SetIn([IO.StringReader]::new($raw))
  [Console]::SetError($errW)
  $global:CodaiHookPayload = $raw
  $global:LASTEXITCODE = 0
  $out = ''
  try { $out = (& $path 2>$null | ForEach-Object { "$_" }) -join "`n" } catch { }
  finally {
    [Console]::SetError($realErr); [Console]::SetOut($realOut)
    Remove-Variable -Name CodaiHookPayload -Scope Global -ErrorAction SilentlyContinue
  }
  [pscustomobject]@{ Out = "$out"; Err = $errW.ToString().TrimEnd() }
}

$contexts = @()
foreach ($c in $children) {
  $r = $null
  try { $r = Invoke-PostChild $c } catch { }
  if (-not $r -or -not $r.Out.Trim()) { continue }
  # A child prints exactly one JSON object; take its additionalContext. Anything that does not parse is
  # dropped rather than passed through: two concatenated objects would be invalid output for the harness.
  foreach ($line in @($r.Out -split "`n")) {
    $t = $line.Trim()
    if (-not $t.StartsWith('{')) { continue }
    try {
      $j = $t | ConvertFrom-Json
      $ctx = "$($j.hookSpecificOutput.additionalContext)"
      if ($ctx) { $contexts += $ctx }
    } catch { }
  }
}

if ($contexts.Count -gt 0) {
  $obj = @{ hookSpecificOutput = @{ hookEventName = 'PostToolUse'; additionalContext = ($contexts -join "`n`n") } }
  $realOut.WriteLine(($obj | ConvertTo-Json -Compress -Depth 4))
  $realOut.Flush()
}
exit 0
