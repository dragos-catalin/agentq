# 2026-11-29: the resident client's DEADLINE property, as a suite that does not judge the machine.
#
# Why this file exists. verify-resident.ps1 case 5 asserts the client comes back inside
# [DeadlineMs-1500, DeadlineMs+4000] ms against a peer that accepts and never answers. The UPPER edge of
# that window measures the FALLBACK SPAWN, not the client: the same installed binary answered the same case
# in 4027 ms isolated (inside the window) and in 8234 / 12229 ms while a sibling gate held `build:machine`
# (outside it) - the client honoured its 3 s budget in all three runs, it simply had to take the classic
# path. The property case 5 exists for is narrower and load-independent:
#
#   a client facing a peer that ACCEPTS and then stays SILENT must come back by its OWN budget,
#   instead of waiting for the peer (which holds the connection for 30 s).
#
# This suite proves exactly that, without the live pipe name and without a running host:
#   - a silent peer is started on a UNIQUE pipe name, so no live server can answer the call;
#   - the client runs against it with HOOKC_TIMEOUT_MS = 3000 and the deny payload;
#   - it must      return the SAME deny answer,
#                  have FALLEN BACK (the silent peer cannot have produced an answer),
#                  come back in [1500, HoldSec*1000 - 5000] ms, i.e. well BEFORE the peer's patience,
#                  and exit 0.
# The window's upper edge is anchored on the PEER's hold, never on the box - which is the whole point.
#
# Environment. The dynamic half needs Windows, a compiled client and the fixture. When any of those is
# missing it reports SKIPPED with the reason and the suite still runs its static half, so it is never
# vacuous (the static half pins the contract in verify-resident.ps1 that makes case 5 meaningful) and never
# red for an environment it cannot control.
#
# Non-vacuity. Point -Script at a MUTATED copy and the static half must go red; case M performs that
# mutation on a copy in %TEMP%, so the suite proves itself without editing anything in the repo.
[CmdletBinding()]
param(
    [string]$Script,
    [string]$ResidentDir = '',
    [string]$Pwsh = 'pwsh'
)

# 2026-11-30: Windows PowerShell 5.1 -- the shell VS Code runs hooks with -- leaves
# $PSScriptRoot / $PSCommandPath EMPTY while evaluating a param DEFAULT in a script that
# also declares [CmdletBinding()]. A plain reference binds '' silently (the hook then does
# nothing and says nothing) and a cmdlet call in the default throws at BIND time, so the
# script dies before its first line. Measured live: this hook stopped starting its audit,
# and test-no-permission-stop.ps1 could not run under 5.1 at all. Resolved in the BODY.
# ...and the SUBJECT is not in this directory (2026-11-30): see the note in test-verify-resident-freshness.ps1.
# `$PSScriptRoot` here is the tests DIRECTORY, which the existence check below refuses as a script.
if (-not $Script) { $Script = Join-Path $PSScriptRoot '..\hooks\resident\verify-resident.ps1' }

$ErrorActionPreference = 'Continue'
$pass = 0
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Output "PASS $Name" }
    else { $script:fail++; Write-Output "FAIL $Name$(if ($Detail) { ' - ' + $Detail })" }
}
function Note([string]$Text) { Write-Output "note: $Text" }

$scriptPath = (Resolve-Path -LiteralPath $Script).ProviderPath
if (-not [IO.File]::Exists($scriptPath)) {
    Write-Output "FAIL 0 the verifier under test exists - $scriptPath"
    Write-Output 'resident deadline: pass=0 fail=1'
    exit 1
}

# Comment-stripped source: the prose in that file names these calls too, and a raw-text index would match
# a comment instead of the call (same technique as test-verify-resident-freshness.ps1 case 3).
$code = ((Get-Content -LiteralPath $scriptPath) | Where-Object { -not $_.TrimStart().StartsWith('#') }) -join "`n"

$skip = $null
if ($env:OS -ne 'Windows_NT') { $skip = "not Windows (named pipes + a PE client)" }

$root = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'aqdeadline-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$peer = $null
try {
    [void][IO.Directory]::CreateDirectory($root)

    # ---- static half: the contract that makes case 5 mean anything --------------------------------
    $iFixture = $code.IndexOf("Join-Path `$here 'dummy-silent.ps1'")
    Check '1 the deadline case starts the SILENT FIXTURE from the script directory' ($iFixture -ge 0) "index=$iFixture"
    Check '2 that fixture start is BOUNDED (-HoldSec), so it cannot outlive the run' ($code -match "'-HoldSec'")
    Check '3 the deadline case caps the client elapsed (fallback must not wait for the peer)' ($code -match '\$rd\.ms -le')
    Check '4 the deadline case also floors it (a client that returns instantly never tried the pipe)' ($code -match '\$rd\.ms -ge \(\$DeadlineMs - 1500\)')
    Check '5 the case drives the client budget through the environment, not a fixed constant' ($code -match 'HOOKC_TIMEOUT_MS')

    $mBound = $code.Replace('$rd.ms -ge ($DeadlineMs - 1500)', '$rd.ms -ge 0')
    Check 'M MUTATION: dropping the lower bound turns case 4 red, so it is not vacuous' `
        (($mBound -cne $code) -and ($mBound -notmatch '\$rd\.ms -ge \(\$DeadlineMs - 1500\)')) "applied=$($mBound -cne $code)"

    # ---- dynamic half: the property itself --------------------------------------------------------
    if (-not $skip) {
        $cands = @()
        if ($ResidentDir) { $cands += $ResidentDir }
        $cands += (Join-Path $env:USERPROFILE '.copilot\hooks\resident')
        $cands += (Join-Path $PSScriptRoot '..\hooks\resident')
        $resDir = $cands | Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'dummy-silent.ps1')) } | Select-Object -First 1
        if (-not $resDir) { $skip = 'no directory holding dummy-silent.ps1 (looked at the live dir and the repo)' }
        else {
            $client = @((Join-Path $resDir 'hookc.exe'), (Join-Path $resDir 'hookc4.exe')) |
                Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
            $guard = Join-Path $env:USERPROFILE '.copilot\hooks\hook-pre.ps1'
            if (-not $client) { $skip = "no compiled client in $resDir (build it with build-client.ps1)" }
            elseif (-not (Test-Path -LiteralPath $guard)) { $skip = "no guard to fall back to at $guard" }
        }
    }

    if ($skip) {
        Note "dynamic half SKIPPED - $skip"
    } else {
        $hold = 30
        $pipe = 'aq-deadline-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $payload = '{"hook_event_name":"PreToolUse","session_id":"aq-deadline","tool_name":"run_in_terminal","tool_input":{"command":"git reset --hard"},"cwd":"E:\\gh\\vitals"}'
        $fixture = Join-Path $resDir 'dummy-silent.ps1'

        $peer = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $fixture, '-PipeName', $pipe, '-HoldSec', "$hold") -WindowStyle Hidden -PassThru
        $bound = $false
        for ($i = 0; $i -lt 24; $i++) {
            Start-Sleep -Milliseconds 250
            if (@([IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -like "*$pipe*" }).Count) { $bound = $true; break }
        }
        Check '6 the silent peer bound its OWN unique pipe (nothing else can answer this call)' $bound "pipe=$pipe"

        if ($bound) {
            $so = Join-Path $root 'client.out'
            $se = Join-Path $root 'client.err'
            $env:HOOKC_TIMEOUT_MS = '3000'
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $payload | & $client $guard $pipe 1> $so 2> $se
            $rc = $LASTEXITCODE
            $sw.Stop()
            Remove-Item Env:HOOKC_TIMEOUT_MS -EA SilentlyContinue
            $ms = [int]$sw.Elapsed.TotalMilliseconds
            $err = (Get-Content -LiteralPath $se -Raw -Encoding utf8 -EA SilentlyContinue)
            $answer = (Get-Content -LiteralPath $so -Raw -Encoding utf8 -EA SilentlyContinue)

            Check '7 the client exits 0' ($rc -eq 0) "exit=$rc"
            Check '8 it produced the SAME deny answer the classic path produces' ("$answer" -match '"permissionDecision"\s*:\s*"deny"') "$answer"
            Check '9 it FELL BACK - the silent peer cannot have answered it' ("$err" -match 'falling back') "$err"
            Check '10 it came back by its OWN budget, NOT the peer patience' ($ms -lt ($hold * 1000 - 5000)) "ms=$ms bound=$($hold*1000-5000)"
            Check '11 it did not return instantly (it really tried the pipe)' ($ms -ge 1500) "ms=$ms"
            Note "measured: client returned in $ms ms against a peer holding for $($hold * 1000) ms"
        }
    }
}
finally {
    Remove-Item Env:HOOKC_TIMEOUT_MS -ErrorAction SilentlyContinue
    if ($peer -and -not $peer.HasExited) { Stop-Process -Id $peer.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($skip) { Write-Output "resident deadline: pass=$pass fail=$fail (dynamic half skipped - $skip)" }
else { Write-Output "resident deadline: pass=$pass fail=$fail" }
if ($fail) { exit 1 } else { Write-Output 'ALL PASS'; exit 0 }
