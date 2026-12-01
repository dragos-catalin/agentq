# hook-stop.ps1 - ONE powershell.exe for the whole Stop chain (2026-12-01, owner ticket 00:47Z).
#
# WHY: the chain was five separate hooks, so the harness spawned five powershell.exe per turn END
# (measured 547 + 569 + 448 + 465 + 590 = 2622 ms, floor 236 ms per spawn, classifier import 10 ms).
# Four of those spawns did small work; ~1.18 s per turn was pure process startup.
#
# HOW: stdin is read ONCE here and handed to each child through CODAI_HOOK_PAYLOAD (each child
# prefers that variable and keeps its stdin read as the standalone fallback). Children run with
# '&', in-process; a child's 'exit' ends only the child (verified experimentally before writing
# this). The harness still receives EXACTLY ONE JSON object on stdout.
#
# ORDER, and why it stops early: the two hooks that can BLOCK run first, and if either answers,
# the observers are skipped - a blocked turn continues, so its handoff capture and its light
# pulse are not lost, they simply happen on the turn that actually ends.
#
# FAIL-OPEN like no-permission-stop: any unexpected error must allow the turn. A Stop hook that
# errors is noise in every session; allowing one turn is recoverable.
$ErrorActionPreference = 'Continue'
try {
    $inputReader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false, $true), $true)
    try { $raw = $inputReader.ReadToEnd() } finally { $inputReader.Dispose() }
    if (-not $raw) { exit 0 }
    $env:CODAI_HOOK_PAYLOAD = $raw

    foreach ($blocker in 'no-permission-stop.ps1', 'fleet-stop-gate.ps1') {
        $path = Join-Path $PSScriptRoot $blocker
        if (-not (Test-Path $path)) { continue }
        $out = & $path 2>$null
        if ($out) { $out; exit 0 }
    }

    foreach ($observer in 'copilot-signal.ps1', 'capture-handoff.ps1', 'nudge-parallel.ps1') {
        $path = Join-Path $PSScriptRoot $observer
        if (-not (Test-Path $path)) { continue }
        try { [void](& $path 2>$null) } catch { }
    }
} catch { }
exit 0
