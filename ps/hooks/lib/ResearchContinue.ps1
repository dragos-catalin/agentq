# ResearchContinue.ps1 - the continuous-research LATCH.
#
# Owner request 2026-12-04 (rules ticket 2026-12-04T02:36Z): the standing research agent must not
# be able to stop while the research loop is still open. The Stop hook (no-permission-stop.ps1)
# reads this latch FIRST and, while it is armed, FORCES another turn with a "continue the research
# loop" reason instead of letting a tidy summary end the session. It BYPASSES the hook's runaway
# guard on purpose (the user asked for exactly that), so its ONLY safety is the expiry stamped in
# the file and a plain -Clear.
#
# Latch file: ~/.codai/coord/research-continue.json   (override with $env:CODAI_RESEARCH_LATCH for tests)
# Shape:      { "armed": true, "at": <iso>, "by": "<who>", "reason": "...", "expires": <iso> }
#
#   pwsh -NoProfile -File research-continue.ps1 -Arm -Hours 24 -Reason "continuous research"
#   pwsh -NoProfile -File research-continue.ps1 -Status
#   pwsh -NoProfile -File research-continue.ps1 -Clear -Reason "registry exhausted"

function Get-ResearchContinueLatchPath {
    if ($env:CODAI_RESEARCH_LATCH) { return $env:CODAI_RESEARCH_LATCH }
    return (Join-Path $HOME '.codai\coord\research-continue.json')
}

function ConvertTo-RcInstant {
    # ConvertFrom-Json (PS7) turns an ISO string into a [datetime]; PS5.1 leaves it a string.
    # NEVER round-trip through a culture-formatted string: "$date" -> "12/04/2026 17:45" re-parsed
    # in en-US flips month/day and a live latch looks expired (this exact bug was caught by the test).
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    try { return [datetime]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
    catch { return $null }
}

# Returns a hashtable when the latch is ARMED and NOT expired; $null otherwise. Never throws.
function Get-ResearchContinueLatch {
    try {
        $p = Get-ResearchContinueLatchPath
        if (-not (Test-Path $p)) { return $null }
        $o = Get-Content $p -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if (-not $o) { return $null }
        if ($o.armed -eq $false) { return $null }
        if ($o.expires) {
            $exp = ConvertTo-RcInstant $o.expires
            if ($exp -and $exp -lt (Get-Date).ToUniversalTime()) { return $null }
        }
        $atIso = $null; if ($o.at) { $d = ConvertTo-RcInstant $o.at; if ($d) { $atIso = $d.ToString('o') } }
        $expIso = $null; if ($o.expires) { $d = ConvertTo-RcInstant $o.expires; if ($d) { $expIso = $d.ToString('o') } }
        return @{ armed = $true; at = $atIso; by = "$($o.by)"; reason = "$($o.reason)"; expires = $expIso; roots = @($o.roots) }
    } catch { return $null }
}

function Set-ResearchContinueLatch {
    param([string]$Reason = 'continuous research loop', [string]$By = 'owner', [double]$Hours = 24, [string[]]$Roots = @())
    $p = Get-ResearchContinueLatchPath
    New-Item -ItemType Directory -Force -Path (Split-Path $p -Parent) | Out-Null
    # 2026-12-05 (owner-ticked): the latch used to be MACHINE-GLOBAL, so arming it anywhere forced
    # EVERY chat on the machine to keep going. Scope it to the roots it was armed for; an empty list
    # falls back to CODAI_RESEARCH_ROOTS / the default research tree at match time.
    $rootList = @($Roots | Where-Object { $_ } | ForEach-Object { "$_" })
    $obj = [pscustomobject]@{
        armed   = $true
        at      = (Get-Date).ToUniversalTime().ToString('o')
        by      = $By
        reason  = $Reason
        expires = (Get-Date).ToUniversalTime().AddHours($Hours).ToString('o')
        roots   = $rootList
    }
    ($obj | ConvertTo-Json) | Set-Content -Path $p -Encoding utf8
    return $obj
}

function Get-ResearchContinueRoots {
    # The roots a latch is confined to: its own stored roots first, then CODAI_RESEARCH_ROOTS
    # (semicolon-separated), then the research tree on this machine. Never empty unless the
    # default is explicitly blanked, so a legacy latch (armed before roots existed) is scoped too.
    param($Latch)
    if ($Latch -and $Latch.roots) {
        $r = @($Latch.roots | Where-Object { $_ } | ForEach-Object { "$_" })
        if ($r.Count -gt 0) { return $r }
    }
    if ($env:CODAI_RESEARCH_ROOTS) {
        $r = @($env:CODAI_RESEARCH_ROOTS -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($r.Count -gt 0) { return $r }
    }
    return @('E:\gh\frontiers')
}

function Test-ResearchContinueApplies {
    # Is the cwd of this turn inside a root the latch is scoped to? Returns $true when the
    # payload carries NO cwd (the harness sometimes omits it): with nothing to scope against,
    # the safe legacy behaviour is to honour the latch. A real VS Code payload always has cwd,
    # so in practice the latch fires ONLY for the research tree it was armed for.
    param([string]$Cwd = '', $Latch)
    if (-not $Cwd) { return $true }
    $sep = [IO.Path]::DirectorySeparatorChar
    $cwdFull = ''
    try { $cwdFull = [IO.Path]::GetFullPath($Cwd).TrimEnd([char[]]'\/') } catch { $cwdFull = "$Cwd".TrimEnd([char[]]'\/') }
    foreach ($r in (Get-ResearchContinueRoots -Latch $Latch)) {
        $rootFull = ''
        try { $rootFull = [IO.Path]::GetFullPath("$r").TrimEnd([char[]]'\/') } catch { $rootFull = "$r".TrimEnd([char[]]'\/') }
        if (-not $rootFull) { continue }
        if ($cwdFull -ieq $rootFull) { return $true }
        if ($cwdFull.Length -gt $rootFull.Length -and
            $cwdFull.Substring(0, $rootFull.Length) -ieq $rootFull -and
            ([IO.Path]::DirectorySeparatorChar -eq $cwdFull[$rootFull.Length] -or [char]'/' -eq $cwdFull[$rootFull.Length] -or [char]'\' -eq $cwdFull[$rootFull.Length])) { return $true }
    }
    return $false
}

function Clear-ResearchContinueLatch {
    param([string]$Reason = '')
    $p = Get-ResearchContinueLatchPath
    if (Test-Path $p) { Remove-Item $p -Force -ErrorAction SilentlyContinue }
    return $true
}
