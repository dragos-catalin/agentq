# Test double for run-build.ps1 in land gates (ADR 0003 W2-5 tests). Logs every gate call; a gate whose
# purpose names a 'blocker' topic waits while $env:FAKE_GATE_HOLD exists (max 2 min); a tree that
# contains bad.txt fails the gate.
param([string]$Root, [switch]$Wait, [int]$TimeoutMin, [string]$Purpose, [string]$Command)
Add-Content -LiteralPath $env:FAKE_GATE_LOG -Value $Purpose
# P1 (2026-12-25, test-land-gate-attest.ps1): the LANDER moves its own slot while its pre-gate runs - what b0b362b5 did in
# codai/task-5 at 15:34:25Z (`checkout` to a new branch at origin/main, 7 s after the pre-gate detached the slot onto its
# merge commit). FAKE_GATE_MOVE_FOR is a regex on the purpose; FAKE_GATE_MOVE_TO is '<new branch>@<start ref>'.
if ($env:FAKE_GATE_MOVE_FOR -and $Purpose -match $env:FAKE_GATE_MOVE_FOR -and "$env:FAKE_GATE_MOVE_TO" -match '^(.+)@(.+)$') {
  & git -C $Root checkout -q -B $Matches[1] $Matches[2] 2>$null
}
# The tree agentq SAYS this gate judges (AGENTQ_GATE_TREE, P1): "<purpose>|<tree>".
if ($env:FAKE_GATE_GATE_TREE_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_GATE_TREE_LOG -Value ("{0}|{1}" -f $Purpose, "$env:AGENTQ_GATE_TREE") }
# A runner that executed nothing: the FIRST call whose purpose matches FAKE_GATE_EXIT64_FOR answers 64 at once.
if ($env:FAKE_GATE_EXIT64_FOR -and $Purpose -match $env:FAKE_GATE_EXIT64_FOR) {
  $m64 = Join-Path (Split-Path -Parent $env:FAKE_GATE_LOG) 'fake-gate-64.done'
  if (-not (Test-Path -LiteralPath $m64)) { New-Item -ItemType File -Force -Path $m64 | Out-Null; exit 64 }
}
# Which tree the gate saw (land pre-gate tests): "<purpose>|<tree hash>|<root>".
if ($env:FAKE_GATE_TREE_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_TREE_LOG -Value ("{0}|{1}|{2}" -f $Purpose, "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim(), $Root) }
# Which placement the caller asked for, so a suite can prove a Windows-only gate wrapper is never
# cloud-placed (test-land-pregate.ps1, 2026-11-26): "<purpose>|<local|auto|cloud|>".
if ($env:FAKE_GATE_WHERE_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_WHERE_LOG -Value ("{0}|{1}" -f $Purpose, "$env:AGENTQ_WHERE") }
# What the gate COMMAND inherited from the land (test-land-share-lock, 2026-12-24): the in-lock gate's link and
# class are one-hop - recorded on its agentq ticket, never inherited by the command. "<purpose>|<for>|<class>".
if ($env:FAKE_GATE_ENV_LOG) { Add-Content -LiteralPath $env:FAKE_GATE_ENV_LOG -Value ("{0}|{1}|{2}" -f $Purpose, "$env:AGENTQ_GATE_FOR", "$env:AGENTQ_GATE_CLASS") }
$i = 0
while ($Purpose -match 'blocker' -and $env:FAKE_GATE_HOLD -and (Test-Path -LiteralPath $env:FAKE_GATE_HOLD) -and $i -lt 240) { Start-Sleep -Milliseconds 500; $i++ }
# A CLOUD gate's evidence (P1): FAKE_GATE_ATTEST=1 writes the log run-build would, under <Root>\.copilot-tmp\build-logs,
# with the cloud client's `[agentq-cloud] queued <id>` line and the runner's `[devcloud] attest ... tree <T>` line for the
# tree this gate actually saw. FAKE_GATE_ATTEST_TREE (for purposes matching FAKE_GATE_ATTEST_FOR, or every call when
# that is unset) attests another tree instead: a cloud run that judged something else.
$bad = Test-Path -LiteralPath (Join-Path $Root 'bad.txt')
if ($env:FAKE_GATE_ATTEST -eq '1') {
  $aSha = "$(git -C $Root rev-parse HEAD 2>$null)".Trim(); $aTree = "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if ($env:FAKE_GATE_ATTEST_TREE -and (-not $env:FAKE_GATE_ATTEST_FOR -or $Purpose -match $env:FAKE_GATE_ATTEST_FOR)) { $aTree = $env:FAKE_GATE_ATTEST_TREE }
  $ld = Join-Path $Root '.copilot-tmp\build-logs'
  New-Item -ItemType Directory -Force -Path $ld | Out-Null
  $jid = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
  $body = @(
    "=== $Command", "=== cwd $Root", "=== session $env:AGENTQ_SESSION  started $(Get-Date -Format o)", '',
    "[agentq-cloud] queued $jid on ws-fake (fake/zone) in 0.1s: $Command", '',
    "[devcloud] attest sha $aSha delta e3b0c44298fc tree $aTree (0.1s)",
    "$(if ($bad) { 'gate: FAILED' } else { 'gate: passed' })", '', "[devcloud] exit $(if ($bad) { 1 } else { 0 })"
  )
  [IO.File]::WriteAllLines((Join-Path $ld "$jid-fake-gate.log"), [string[]]$body)
}
if ($bad) { exit 1 }
# A PASSING gate records its verdict for the exact tree it judged, as codai's cloud gate wrapper does since 67b9d97d
# (scripts/ci/cloud-gate-verdict.mjs): an empty file named after HEAD^{tree} in $env:FAKE_GATE_VERDICT_DIR (B5' tests,
# test-land-batch-faults.ps1 E5-E7). Opt-in: unset, nothing is recorded.
if ($env:FAKE_GATE_VERDICT_DIR) {
  $vt = "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if ($vt) { New-Item -ItemType Directory -Force $env:FAKE_GATE_VERDICT_DIR | Out-Null; [IO.File]::WriteAllText((Join-Path $env:FAKE_GATE_VERDICT_DIR $vt), '') }
}
exit 0
