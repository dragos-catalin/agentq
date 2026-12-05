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
    [double]$Hours = 24,
    [string]$Root = ''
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
        "  scope  : $(@($latch.roots | Where-Object { $_ }) -join ', ')$(if (-not @($latch.roots | Where-Object { $_ }).Count) { "(unset -> $env:CODAI_RESEARCH_ROOTS fallback, default E:\gh\frontiers)" })"
    } else {
        "RESEARCH LATCH: clear ($f)"
    }
}

if ($Status -or (-not $Arm -and -not $Clear)) { Show-RcStatus; exit 0 }

if ($Arm) {
    $r = $Reason; if (-not $r) { $r = 'continuous research loop' }
    # 2026-12-05: scope the latch to where it was armed (or an explicit -Root), so it stops being
    # machine-global. Default = the current directory, i.e. the repo the agent is working in.
    $roots = @()
    if ($Root) { $roots = @($Root) } else { $roots = @((Get-Location).Path) }
    [void](Set-ResearchContinueLatch -Reason $r -By 'owner' -Hours $Hours -Roots $roots)
    Show-RcStatus
    exit 0
}

if ($Clear) {
    [void](Clear-ResearchContinueLatch -Reason $Reason)
    "RESEARCH LATCH cleared" + $(if ($Reason) { " ($Reason)" } else { '' })
    Show-RcStatus
    exit 0
}
