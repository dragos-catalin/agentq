# Test double for run-build.ps1 in land gates (ADR 0003 W2-5 tests). Logs every gate call; a gate whose
# purpose names a 'blocker' topic waits while $env:FAKE_GATE_HOLD exists (max 2 min); a tree that
# contains bad.txt fails the gate.
param([string]$Root, [switch]$Wait, [int]$TimeoutMin, [string]$Purpose, [string]$Command)
Add-Content -LiteralPath $env:FAKE_GATE_LOG -Value $Purpose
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
if (Test-Path -LiteralPath (Join-Path $Root 'bad.txt')) { exit 1 }
# A PASSING gate records its verdict for the exact tree it judged, as codai's cloud gate wrapper does since 67b9d97d
# (scripts/ci/cloud-gate-verdict.mjs): an empty file named after HEAD^{tree} in $env:FAKE_GATE_VERDICT_DIR (B5' tests,
# test-land-batch-faults.ps1 E5-E7). Opt-in: unset, nothing is recorded.
if ($env:FAKE_GATE_VERDICT_DIR) {
  $vt = "$(git -C $Root rev-parse 'HEAD^{tree}' 2>$null)".Trim()
  if ($vt) { New-Item -ItemType Directory -Force $env:FAKE_GATE_VERDICT_DIR | Out-Null; [IO.File]::WriteAllText((Join-Path $env:FAKE_GATE_VERDICT_DIR $vt), '') }
}
exit 0
