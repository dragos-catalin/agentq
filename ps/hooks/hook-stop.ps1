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
# 2026-12-16 (owner request): the Stop stage was the one per-turn hook with NO measurement. hook-pre.ps1
# logs every TOOL CALL to <coord>\hooks\cost-yyyyMMdd.jsonl; this writes the Stop stage to a SIBLING
# file, <coord>\hooks\stage-yyyyMMdd.jsonl -- NOT to cost-*.jsonl: that schema is PreToolUse-specific
# (tool/verb/deny/guardMs/gateMs/gateVia) and agentq-slo / agentq-perf / agentq-prune all key on the
# EXACT name `cost-<date>.jsonl`, so a stop row stored there would enter computeHookCost as a tool CALL
# and corrupt its ms / p90 / deny statistics. Same coord resolution, same CreateDirectory, same UTF-8
# no-BOM append and the same 3-try loop as Write-HookCost. Best effort like hook-pre: it can never
# change a Stop verdict, and AGENTQ_NO_HOOK_COST=1 turns it off.
$hookSw = [Diagnostics.Stopwatch]::StartNew()
$hookStartMs = $null
try {
    # Spawn tax, bounded exactly like hook-pre's fresh-process branch: this process IS the call when a
    # fresh powershell.exe is spawned per turn, but a stale warm process's uptime would be a lie. An age
    # of 5 minutes or more is not this call, so the field stays null rather than recording an uptime.
    $age = [math]::Round(([DateTime]::Now - [Diagnostics.Process]::GetCurrentProcess().StartTime).TotalMilliseconds)
    if ($age -ge 0 -and $age -lt 300000) { $hookStartMs = $age }
} catch { }
$script:stageSid = ''
function Write-HookStageCost([string]$Kind) {
    if ($env:AGENTQ_NO_HOOK_COST -eq '1') { return }
    try {
        $coord = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
        $dir = Join-Path $coord 'hooks'
        [void][IO.Directory]::CreateDirectory($dir)
        $now = [DateTime]::UtcNow
        $start = if ($null -ne $hookStartMs) { "$hookStartMs" } else { 'null' }
        $line = '{{"ts":"{0}","kind":"{1}","ms":{2},"startMs":{3},"session":"{4}"}}' -f $now.ToString('o'), $Kind, [long]$hookSw.ElapsedMilliseconds, $start, $script:stageSid
        $file = Join-Path $dir ("stage-{0}.jsonl" -f $now.ToString('yyyyMMdd'))
        $enc = New-Object Text.UTF8Encoding $false
        for ($try = 0; $try -lt 3; $try++) {
            try { [IO.File]::AppendAllText($file, $line + "`n", $enc); break } catch { Start-Sleep -Milliseconds 15 }
        }
    } catch { }
}
try {
    $inputReader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false, $true), $true)
    try { $raw = $inputReader.ReadToEnd() } finally { $inputReader.Dispose() }
    if (-not $raw) { exit 0 }
    $m = [regex]::Match($raw, '"session_id"\s*:\s*"([^"\\]{1,80})"'); if ($m.Success) { $script:stageSid = $m.Groups[1].Value }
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
} catch { } finally { Write-HookStageCost -Kind 'stop' }
exit 0
