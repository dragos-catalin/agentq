# test-research-continue.ps1 - the continuous-research latch.
#
# Proves: (1) all three files parse; (2) with the latch ARMED the Stop hook emits a block whose
# reason says CONTINUE THE RESEARCH LOOP; (3) with the latch clear (or expired) the hook does NOT
# emit that reason; (4) the CLI -Arm/-Clear round-trips. It touches only temp files (CODAI_RESEARCH_LATCH,
# CODAI_STOP_STATE_DIR) - never the live latch or the live stop-state dir.
$ErrorActionPreference = 'Continue'
$here = $PSScriptRoot
$pass = 0; $fail = 0
function ok($name, $cond) { if ($cond) { Write-Output "PASS  $name"; $script:pass++ } else { Write-Output "FAIL  $name"; $script:fail++ } }

$hook = Join-Path $here 'no-permission-stop.ps1'
$lib  = Join-Path $here 'lib\ResearchContinue.ps1'
$cli  = Join-Path $here 'research-continue.ps1'

# ---- 1. parse ----
foreach ($f in @($hook, $lib, $cli)) {
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput((Get-Content $f -Raw), [ref]$t, [ref]$e)
    ok ("parses: " + (Split-Path $f -Leaf)) ($e.Count -eq 0)
}

# ---- temp env ----
$tmp = Join-Path $env:TEMP ("rc-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$latchFile = Join-Path $tmp 'research-continue.json'
$stateDir  = Join-Path $tmp 'state'
$env:CODAI_RESEARCH_LATCH = $latchFile
$env:CODAI_STOP_STATE_DIR = $stateDir
$env:CODAI_HOOK_PAYLOAD = '{"hook_event_name":"Stop","session_id":"rc-test","assistant_response":"All done for now - I will wait.","transcript_path":""}'

function Run-Hook {
    $out = & pwsh -NoProfile -File $hook 2>$null
    return ($out | Out-String)
}

# ---- 2. armed -> block with the research reason ----
. $lib
[void](Set-ResearchContinueLatch -Reason 'unit-test' -Hours 1)
$armed = Run-Hook
ok 'armed: hook emits a block' ($armed -match '"decision"\s*:\s*"block"')
ok 'armed: reason says CONTINUE THE RESEARCH LOOP' ($armed -match 'CONTINUE THE RESEARCH LOOP')
ok 'armed: block is Kind research-continue (logged)' (Test-Path (Join-Path $stateDir 'blocked.jsonl'))

# 2026-12-05 (idea d): the latch must be SCOPED to a repo, not machine-global. Armed with an
# explicit root it fires only for a turn whose cwd is inside that root.
$scopedRoot = Join-Path $tmp 'research-repo'
$otherRoot = Join-Path $tmp 'other-repo'
New-Item -ItemType Directory -Force -Path $scopedRoot | Out-Null
New-Item -ItemType Directory -Force -Path $otherRoot | Out-Null
[void](Set-ResearchContinueLatch -Reason 'scoped' -Hours 1 -Roots @($scopedRoot))
$savePayload = $env:CODAI_HOOK_PAYLOAD
$env:CODAI_HOOK_PAYLOAD = (@{ hook_event_name = 'Stop'; session_id = 'rc-test'; assistant_response = 'All done for now - I will wait.'; transcript_path = ''; cwd = $scopedRoot } | ConvertTo-Json -Compress)
$inScope = Run-Hook
ok 'scoped: cwd inside the root -> still blocks' ($inScope -match 'CONTINUE THE RESEARCH LOOP')
$env:CODAI_HOOK_PAYLOAD = (@{ hook_event_name = 'Stop'; session_id = 'rc-test'; assistant_response = 'All done for now - I will wait.'; transcript_path = ''; cwd = $otherRoot } | ConvertTo-Json -Compress)
$outScope = Run-Hook
ok 'scoped: cwd OUTSIDE the root -> latch ignored' (-not ($outScope -match 'CONTINUE THE RESEARCH LOOP'))
$env:CODAI_HOOK_PAYLOAD = $savePayload

# ---- 3. clear -> no research block ----
[void](Clear-ResearchContinueLatch)
$cleared = Run-Hook
ok 'clear: hook does NOT emit the research reason' (-not ($cleared -match 'CONTINUE THE RESEARCH LOOP'))

# ---- 4. expired -> treated as clear ----
@{
    armed = $true; at = '2020-01-01T00:00:00Z'; by = 'test'; reason = 'old';
    expires = '2020-01-01T01:00:00Z'
} | ConvertTo-Json | Set-Content -Path $latchFile -Encoding utf8
$expired = Run-Hook
ok 'expired: hook does NOT emit the research reason' (-not ($expired -match 'CONTINUE THE RESEARCH LOOP'))
ok 'expired: Get-ResearchContinueLatch returns null' ($null -eq (Get-ResearchContinueLatch))

# ---- 5. CLI round-trip ----
& pwsh -NoProfile -File $cli -Arm -Hours 2 -Reason 'cli-test' | Out-Null
ok 'cli -Arm arms the latch' ($null -ne (Get-ResearchContinueLatch))
& pwsh -NoProfile -File $cli -Clear -Reason 'done' | Out-Null
ok 'cli -Clear clears the latch' ($null -eq (Get-ResearchContinueLatch))

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Output "cases: $($pass + $fail), passed: $pass, failed: $fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
