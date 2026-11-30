<#
.SYNOPSIS
  Suite for the askQuestions CLOSING-STEP advisory in guard-tooluse.ps1 (owner 2026-11-30).

.DESCRIPTION
  The owner's complaint: "the final question is not the right one -- I want the two options, whether I
  have anything to add or to finish the work and the ticked ideas and stop after that turn, or to write
  free text with what else I have".

  Root cause found 2026-11-30: the always-on rule files prescribe the OPPOSITE shape
  (agent-behavior.md: "a free-form question, always last ... type: 'text', or an option-less question
  with allowFreeformInput: true"; core.instructions.md: "An askQuestions round ALWAYS ends with a
  free-form question"), while the PRODUCT contract (packages/agent-core/spec/tools-v2.json, ask_user)
  already says the closing step must be a checklist the user ticks. A fresh chat reads the rule, not the
  memory note, so every agent produced a bare text box.

  The rules are trust surface (an owner ticket is needed), so the enforceable half is HERE: guard-tooluse
  warns on the CALL, before the round is shown, and the agent can fix it in the same turn.

  Cases are the shapes actually sent (VS Code `questions[]` and the flattened single-question form), both
  directions of the discriminator, the throttle, and a MUTATION arm proving the check can fail.

  Run: pwsh -NoProfile -File test-guard-ask-closing.ps1
#>
[CmdletBinding()]
param([string]$HookRoot, [switch]$Quiet)
$ErrorActionPreference = 'Stop'
if (-not $HookRoot) { $HookRoot = $PSScriptRoot }
$guard = Join-Path $HookRoot 'guard-tooluse.ps1'
if (-not (Test-Path $guard)) { Write-Host "guard not found: $guard" -ForegroundColor Red; exit 1 }

$script:Pass = 0; $script:Fail = 0

# Windows PowerShell 5.1 promotes a native child's STDERR to a terminating ErrorRecord under
# $ErrorActionPreference='Stop' (the guard writes its advisory to stderr), so a plain pipeline read of
# the child would abort the suite on the exact behaviour under test. Capture both pipes with a real
# process instead - the same shape test-no-permission-stop.ps1 uses for its hook.
function Invoke-GuardRaw {
    param([string]$GuardPath, [string]$Json)
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = if ($PSVersionTable.PSEdition -eq 'Desktop') { Join-Path $PSHOME 'powershell.exe' } else { Join-Path $PSHOME 'pwsh.exe' }
    $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $GuardPath + '"'
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $proc = [Diagnostics.Process]::new(); $proc.StartInfo = $start
    try {
        [void]$proc.Start()
        $so = $proc.StandardOutput.ReadToEndAsync(); $se = $proc.StandardError.ReadToEndAsync()
        $proc.StandardInput.Write($Json); $proc.StandardInput.Close()
        [void]$proc.WaitForExit(30000)
        return [pscustomobject]@{ Out = $so.GetAwaiter().GetResult(); Err = $se.GetAwaiter().GetResult(); Code = $proc.ExitCode }
    }
    finally { $proc.Dispose() }
}

function Assert-Ask {
    param([string]$Name, [hashtable]$ToolInput, [bool]$ShouldWarn, [string]$GuardPath = $guard, [string]$Session = '')
    # Each case gets its OWN session id: the advisory is throttled per session, so a shared id would
    # make the second case silent and the suite would read a throttle as a wrong verdict.
    if (-not $Session) { $Session = "ask-$([guid]::NewGuid())" }
    $payload = @{ hook_event_name = 'PreToolUse'; tool_name = 'vscode_askQuestions'; session_id = $Session; tool_input = $ToolInput } | ConvertTo-Json -Compress -Depth 12
    $r = Invoke-GuardRaw -GuardPath $GuardPath -Json $payload
    $warned = ("$($r.Out) $($r.Err)" -match 'askQuestions closing step')
    if ($warned -eq $ShouldWarn) {
        $script:Pass++; if (-not $Quiet) { Write-Host "  PASS  $Name" -ForegroundColor DarkGreen }
    }
    else {
        $script:Fail++
        Write-Host "  FAIL  $Name (warned=$warned, wanted $ShouldWarn, exit $($r.Code))" -ForegroundColor Red
        if ("$($r.Out)".Trim()) { Write-Host "        stdout: $("$($r.Out)".Trim().Substring(0, [Math]::Min(150, "$($r.Out)".Trim().Length)))" -ForegroundColor DarkRed }
    }
}
function Closing([string]$stopLabel) {
    return @(
        [ordered]@{ label = 'Nimic de adaugat - continua'; description = 'nimic de adaugat'; recommended = $true },
        [ordered]@{ label = $stopLabel; description = 'inchide si opreste-te' }
    )
}

Write-Host "`n== the closing step the owner asked for ==" -ForegroundColor Cyan
Assert-Ask 'two options + free text -> no warning' @{ questions = @(
        [ordered]@{ header = 'Scope'; question = 'Pana unde?' }
        [ordered]@{ header = 'Altceva?'; question = 'Ceva de adaugat?'; options = (Closing 'Termina tot ce e bifat si opreste-te dupa acest tur') }
    ) } $false

Assert-Ask 'English closing step also accepted' @{ questions = @(
        [ordered]@{ header = 'Anything else?'; question = 'Anything to add?'; options = (Closing 'Finish everything and stop after this turn') }
    ) } $false

Assert-Ask 'allowFreeformInput explicitly true -> no warning' @{ questions = @(
        [ordered]@{ header = 'Anything else?'; question = 'Anything to add?'; allowFreeformInput = $true; options = (Closing 'Finish everything and stop after this turn') }
    ) } $false

Write-Host "`n== the shapes he complained about ==" -ForegroundColor Cyan
Assert-Ask 'bare text question, no options (what the rule file prescribes)' @{ questions = @(
        [ordered]@{ header = 'Altceva?'; question = 'Anything else to add or that I misunderstood?' }
    ) } $true

Assert-Ask 'a single option' @{ questions = @(
        [ordered]@{ header = 'Altceva?'; question = 'Anything to add?'; options = @([ordered]@{ label = 'Nimic de adaugat - continua'; recommended = $true }) }
    ) } $true

Assert-Ask 'two options but no way to stop' @{ questions = @(
        [ordered]@{ header = 'Altceva?'; question = 'Anything to add?'; options = @(
                [ordered]@{ label = 'Nimic de adaugat'; recommended = $true },
                [ordered]@{ label = 'Reia intrebarile' }) }
    ) } $true

Assert-Ask 'free text switched off' @{ questions = @(
        [ordered]@{ header = 'Altceva?'; question = 'Anything to add?'; allowFreeformInput = $false; options = (Closing 'Termina tot si opreste-te dupa acest tur') }
    ) } $true

Assert-Ask 'ideas multiSelect left LAST (no closing step)' @{ questions = @(
        [ordered]@{ header = 'Idei'; question = 'Ce bifezi?'; multiSelect = $true; options = @(
                [ordered]@{ label = 'idea 1'; recommended = $true }, [ordered]@{ label = 'idea 2'; recommended = $true }) }
    ) } $true

Write-Host "`n== flattened single-question form (question + options at the top level) ==" -ForegroundColor Cyan
Assert-Ask 'flattened, proper closing step' @{ question = 'Anything to add?'; options = (Closing 'Termina tot si opreste-te dupa acest tur') } $false
Assert-Ask 'flattened, no options' @{ question = 'Anything to add?' } $true

Write-Host "`n== other tools are untouched ==" -ForegroundColor Cyan
$r = Invoke-GuardRaw -GuardPath $guard -Json (@{ hook_event_name = 'PreToolUse'; tool_name = 'run_in_terminal'; tool_input = @{ command = 'git status' } } | ConvertTo-Json -Compress -Depth 6)
if ("$($r.Out) $($r.Err)" -notmatch 'askQuestions') { $script:Pass++; if (-not $Quiet) { Write-Host '  PASS  a terminal command is not warned about' -ForegroundColor DarkGreen } }
else { $script:Fail++; Write-Host '  FAIL  warn leaked onto a non-ask tool' -ForegroundColor Red }

Write-Host "`n== the throttle (one reminder per session per 10 minutes) ==" -ForegroundColor Cyan
$sidT = "throttle-$([guid]::NewGuid())"
$badJson = @{ hook_event_name = 'PreToolUse'; tool_name = 'vscode_askQuestions'; session_id = $sidT
    tool_input = @{ questions = @([ordered]@{ header = 'Altceva?'; question = 'Anything to add?' }) } } | ConvertTo-Json -Compress -Depth 12
$o1 = Invoke-GuardRaw -GuardPath $guard -Json $badJson
$o2 = Invoke-GuardRaw -GuardPath $guard -Json $badJson
$t1 = "$($o1.Out) $($o1.Err)" -match 'askQuestions closing step'
$t2 = "$($o2.Out) $($o2.Err)" -match 'askQuestions closing step'
if ($t1 -and -not $t2) {
    $script:Pass++; if (-not $Quiet) { Write-Host '  PASS  warns once per session, then stays quiet' -ForegroundColor DarkGreen }
}
else { $script:Fail++; Write-Host "  FAIL  throttle: first=$t1 second=$t2" -ForegroundColor Red }

Write-Host "`n== the check can fail (mutation) ==" -ForegroundColor Cyan
# Replace the WHOLE discriminator assignment: an earlier attempt only neutered its first alternative,
# and the Romanian one still matched the very label the case uses, so the "mutation" changed nothing and
# the arm reported a FALSE survivor.
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ("askclose-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
$copy = Join-Path $sandbox 'guard-tooluse.ps1'
$orig = [IO.File]::ReadAllText($guard)
$rxMut = '(?m)^[ \t]*\$askHasStop = .*$'
$hits = ([regex]::Matches($orig, $rxMut)).Count
$mutated = if ($hits -eq 1) { [regex]::Replace($orig, $rxMut, '    $askHasStop = $false') } else { $orig }
$broken = $false
if ($hits -ne 1 -or $mutated -eq $orig) { $broken = $true; Write-Host "  BROKEN mutant: matched $hits time(s), changed=$($mutated -ne $orig)" -ForegroundColor Red }
else {
    [IO.File]::WriteAllText($copy, $mutated, (New-Object Text.UTF8Encoding($true)))
    # The case that is ALLOWED before the mutation: a PROPER closing step. With the discriminator blind
    # it must start warning - that flip is the whole point.
    Assert-Ask 'mutant KILLED (a proper closing step is now flagged)' @{ questions = @(
            [ordered]@{ header = 'Altceva?'; question = 'Anything to add?'; options = (Closing 'Termina tot si opreste-te dupa acest tur') }
        ) } $true -GuardPath $copy
}
Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
if ($script:Fail -or $broken) { Write-Host "FAIL $script:Fail (broken=$broken)" -ForegroundColor Red; exit 1 }
Write-Host "PASS $script:Pass   FAIL 0" -ForegroundColor Green
exit 0
