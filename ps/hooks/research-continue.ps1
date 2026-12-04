# research-continue.ps1 - arm, inspect or CLEAR the continuous-research LATCH.
#
# While the latch is ARMED, the Stop hook (no-permission-stop.ps1) refuses to let the research
# agent end a turn with a summary: it returns a block reason that says CONTINUE THE RESEARCH LOOP.
# It bypasses the usual runaway guard by design (owner request 2026-12-04), so the only bounds are
# the -Hours expiry and this -Clear.
#
#   pwsh -NoProfile -File research-continue.ps1 -Arm -Hours 24 -Reason "continuous research"
#   pwsh -NoProfile -File research-continue.ps1 -Status
#   pwsh -NoProfile -File research-continue.ps1 -Clear -Reason "registry exhausted"
[CmdletBinding()]
param(
    [switch]$Arm,
    [switch]$Clear,
    [switch]$Status,
    [string]$Reason = '',
    [double]$Hours = 24
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\ResearchContinue.ps1')

function Show-RcStatus {
    $latch = Get-ResearchContinueLatch
    $f = Get-ResearchContinueLatchPath
    if ($latch) {
        "RESEARCH LATCH: ARMED"
        "  file   : $f"
        "  at     : $($latch.at)"
        "  by     : $($latch.by)"
        "  reason : $($latch.reason)"
        "  expires: $($latch.expires)"
    } else {
        "RESEARCH LATCH: clear ($f)"
    }
}

if ($Status -or (-not $Arm -and -not $Clear)) { Show-RcStatus; exit 0 }

if ($Arm) {
    $r = $Reason; if (-not $r) { $r = 'continuous research loop' }
    [void](Set-ResearchContinueLatch -Reason $r -By 'owner' -Hours $Hours)
    Show-RcStatus
    exit 0
}

if ($Clear) {
    [void](Clear-ResearchContinueLatch -Reason $Reason)
    "RESEARCH LATCH cleared" + $(if ($Reason) { " ($Reason)" } else { '' })
    Show-RcStatus
    exit 0
}
