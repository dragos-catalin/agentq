# B5 + B6 (2026-12-24): one member's fault - or the holder PROCESS's environment - must not sink a land batch.
#   B5  Some agent processes on this machine run with a restricted token (Windows RedirectionGuard, os error 448 -
#       a HOST mitigation, never bypassed): they cannot traverse pnpm's links, so codai's pre-push hook, which
#       typechecks any push touching apps/ or packages/, fails with "environment, not a budget verdict" (exit 3).
#       Measured 08:03-08:04Z: WS8's restricted holder took a batch, the push failed, the batch was BISECTED and a
#       healthy topic was reported exit 7. Now: an environment push failure is exit 12 (`land-push-env`), never
#       bisected or quarantined, the absorbed topics go back to the queue unblamed (the holder's own topic is
#       retried alone once); a restricted holder does not absorb a topic whose push needs the toolchain; and a
#       restricted caller whose OWN topic needs it is refused (exit 12) before it queues.
#   B6  The anti-revert guard refused the WHOLE batch when one absorbed member had a stale base (08:49Z,
#       ffad2294's batch with WS7's publish topic: exit 7 for every topic). Now only that member is refused (exit 7,
#       its own result) and the rest of the batch lands.
#   B5' (2026-12-25, coordinator ba444d3f) B5 shipped and refused every restricted codai land touching apps/ or
#       packages/ up front (five lands, 11:10-11:13Z), although codai's hook now accepts such a push on a cloud gate
#       verdict recorded for the EXACT pushed tree (67b9d97d). A repo that declares `landPushVerdictCheck` is no
#       longer refused up front: the land proceeds (journaled), a green tree with no verdict is gated again rather
#       than skipped, and the push goes only on a verdict for the exact tree (journaled) - else exit 12, nothing
#       pushed, nobody blamed (E5-E7). A repo that declares no check keeps the up-front refusal (E4).
# A process is marked restricted with AGENTQ_TEST_TOOLCHAIN_RESTRICTED (a token is per PROCESS; a fixture cannot
# give one process a token the next one lacks). The repo's test pre-push hook fails exactly like codai's when the
# pushing process is marked and the push touches packages/. Isolated in %TEMP%.
param(
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'),
  [string]$FakeGate = (Join-Path $PSScriptRoot 'fake-gate.ps1')
)
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqlbf-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_AGENT_LIMIT = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_RUN_BUILD = $FakeGate
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
$env:FAKE_GATE_HOLD = Join-Path $tmp 'hold.flag'
foreach ($v in 'AGENTQ_LAND_BATCH', 'AGENTQ_TEST_TOOLCHAIN_RESTRICTED', 'AGENTQ_LAND_TOOLCHAIN_PROBE', 'AGENTQ_NO_FAIRSHARE', 'AGENTQ_PRIORITY_CLASS', 'AGENTQ_GATE_FOR', 'AGENTQ_GATE_CLASS', 'AGENTQ_HELD', 'COPILOT_AGENT_SESSION_ID', 'COPILOT_SESSION_ID', 'AGENTQ_CHAT_ID', 'AGENTQ_NO_LAND_REVERT_GUARD', 'FAKE_GATE_VERDICT_DIR', 'FAKE_VERDICT_DIR', 'AGENTQ_NO_GREEN') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
$procs = [System.Collections.Generic.List[object]]::new()
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function JFile { Join-Path $env:AGENTQ_HOME 'journal.jsonl' }
function JAll([string]$event) { if (-not (Test-Path (JFile))) { return @() }; @(Get-Content (JFile) | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and (-not $event -or $_.event -eq $event) }) }
function DevHas([string]$f) { [bool]("$(git --git-dir=$bare ls-tree -r --name-only dev $f 2>$null)".Trim()) }
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config core.autocrlf false
[IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "a`n"); [IO.File]::WriteAllText((Join-Path $repo 'x.txt'), "x1`nx2`n")
git -C $repo add a.txt x.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
# codai's pre-push behaviour, reduced to its environment branch: a MARKED (restricted) process pushing anything
# under packages/ gets build-perf's own environment verdict, exit 3 - unless a gate verdict is recorded for the EXACT
# pushed tree ($FAKE_VERDICT_DIR/<tree>), which codai's hook accepts since 67b9d97d. Everything else passes.
$hook = @'
#!/bin/sh
if [ -n "$AGENTQ_TEST_TOOLCHAIN_RESTRICTED" ]; then
  while read lref lsha rref rsha; do
    if git diff --name-only "$rsha" "$lsha" 2>/dev/null | grep -q '^packages/'; then
      tree=$(git rev-parse "$lsha^{tree}" 2>/dev/null)
      if [ -n "$FAKE_VERDICT_DIR" ] && [ -n "$tree" ] && [ -f "$FAKE_VERDICT_DIR/$tree" ]; then
        echo "BUILD-PERF-FAST-SKIPPED tree=$tree" >&2
        continue
      fi
      echo "x build-perf could not measure typecheck (environment, not a budget verdict):" >&2
      echo "  typecheck.uncached: gate failed: environment error, not a typecheck result: pnpm/turbo could not traverse a symlink from this process (Windows os error 448, restricted token); re-run from an unrestricted shell" >&2
      echo "husky - pre-push script failed (code 3)" >&2
      exit 3
    fi
  done
fi
exit 0
'@
[IO.File]::WriteAllText((Join-Path $repo '.git\hooks\pre-push'), ($hook -replace "`r`n", "`n"))
$cfg = Join-Path $tmp 'cfg.json'; $env:AGENTQ_CONFIG = $cfg
'{"taskSlotsPerRepo":4,"taskSlotsMachine":6,"minFreeCommitGB":0,"landBatch":{"repo":true},"landBatchMax":3,"landHookToolchainPaths":{"repo":["packages/**"]}}' | Set-Content $cfg
# B5' (E5-E7): the same config plus a verdict check - a .cmd that answers whether a verdict is recorded for {tree},
# the stand-in for codai's `node scripts/ci/cloud-gate-verdict.mjs verify --tree {tree}`.
$verdictDir = Join-Path $tmp 'verdicts'; New-Item -ItemType Directory -Force $verdictDir | Out-Null
$env:FAKE_VERDICT_DIR = ($verdictDir -replace '\\', '/')
$vcheck = Join-Path $tmp 'verdict-check.cmd'
Set-Content -LiteralPath $vcheck -Encoding ascii -Value @(
  '@echo off',
  "if exist `"$verdictDir\%~1`" (echo verdict recorded for tree %~1& exit /b 0)",
  'echo no verdict recorded for tree %~1',
  'exit /b 1')
$cfg2 = Join-Path $tmp 'cfg2.json'
$c2 = Get-Content $cfg -Raw | ConvertFrom-Json -AsHashtable; $c2['landPushVerdictCheck'] = @{ repo = "`"$vcheck`" {tree}" }
$c2 | ConvertTo-Json -Depth 5 | Set-Content $cfg2
$src = Join-Path $tmp 'src'
git clone -q $bare $src 2>$null; git -C $src config core.autocrlf false
function Topic([string]$name, [string]$file) {
  git -C $src fetch -q origin 2>$null; git -C $src checkout -q -B $name origin/dev
  $p = Join-Path $src $file; New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
  [IO.File]::WriteAllText($p, "$name`n"); git -C $src add -A; git -C $src commit -qm "topic $name"
  git -C $src push -q -f origin $name 2>$null
  git -C $repo fetch -q origin 2>$null
}
function Start-Land([string]$branch, [string]$session, [string]$envSet = '') {
  $outF = Join-Path $tmp "$branch.out"
  $cmd = "`$env:AGENTQ_SESSION='$session'; $envSet Set-Location '$repo'; & pwsh -NoProfile -File '$Aq' land -Branch $branch -Onto dev -Gate 'gate' -Purpose 'land $branch' *> '$outF'; exit `$LASTEXITCODE"
  $p = Start-Process pwsh -ArgumentList @('-NoProfile', '-Command', $cmd) -PassThru -WindowStyle Hidden
  $script:procs.Add($p)
  [pscustomobject]@{ p = $p; out = $outF; branch = $branch }
}
function Out-Of($l) { (Get-Content $l.out -ErrorAction SilentlyContinue) -join "`n" }
function Wait-Queued([int]$n) { for ($i = 0; $i -lt 1200; $i++) { if (@(JAll 'queued' | Where-Object { "$($_.resource)" -eq 'land:repo' }).Count -ge $n) { return $true }; Start-Sleep -Milliseconds 500 }; $false }
function Finish($l) { if (-not $l.p.WaitForExit(900000)) { try { $l.p.Kill($true) } catch {}; return -1 }; $l.p.ExitCode }
# A blocker holds land:repo inside its (held) gate while the waiters queue behind it in order; then the hold is
# released, the blocker lands and the first waiter becomes the holder that may absorb the others.
function Run-Batch([string]$tag, [object[]]$waiters) {
  Set-Content $env:FAKE_GATE_HOLD 'x'
  Topic "blocker-$tag" "blk-$tag.txt"
  $q0 = @(JAll 'queued' | Where-Object { "$($_.resource)" -eq 'land:repo' }).Count
  $b = Start-Land "blocker-$tag" "s-blk-$tag"
  [void](Wait-Queued ($q0 + 1))
  for ($i = 0; $i -lt 1200 -and -not (Select-String -LiteralPath $env:FAKE_GATE_LOG -Pattern "blocker-$tag" -Quiet -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
  $ls = @(); $k = 0
  foreach ($w in $waiters) {
    $k++; $ls += Start-Land $w.branch $w.session "$($w.env)"
    if (-not (Wait-Queued ($q0 + 1 + $k))) { Check "$tag fixture: waiter $($w.branch) reached the queue" $false }
  }
  Start-Sleep -Seconds 2
  Remove-Item $env:FAKE_GATE_HOLD -Force
  $rb = Finish $b
  $codes = @{}; $outs = @{}
  foreach ($l in $ls) { $codes[$l.branch] = Finish $l; $outs[$l.branch] = Out-Of $l }
  [pscustomobject]@{ blocker = $rb; codes = $codes; outs = $outs }
}
Push-Location $repo
try {
  # ---- E1 (pure): the classifier and the probe, on the MEASURED text and a dangling link ----------------------
  $tok = $null; $err = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path -Parent $Aq) 'agentq-v2.ps1'), [ref]$tok, [ref]$err)
  $defs = @('Get-PushFailureEnvHit', 'Test-LandToolchainRestricted') | ForEach-Object { $n = $_; $ast.Find({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true) }
  Check 'E1 fixture: the classifier and the probe exist' (@($defs | Where-Object { $_ }).Count -eq 2)
  if (@($defs | Where-Object { $_ }).Count -eq 2) {
    $e1 = & {
      function Get-Config { @{} }
      foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }
      $measured = @('typecheck.uncached not measured (baseline 35.0s, 0 tasks; machine 86 % busy before the run)', 'husky - pre-push script failed (code 3)', '  typecheck.uncached: gate failed: environment error, not a typecheck result: pnpm/turbo could not traverse a symlink from this process (Windows os error 448, restricted token); re-run from an unrestricted shell')
      $rust = @('pre-push failed: desktop Rust is not rustfmt-clean (CI runs', 'xargs: rustfmt: Permission denied', 'husky - pre-push script failed (code 1)')
      $real = @('pre-push failed: eslint found 3 errors in apps/web/src/x.ts', 'husky - pre-push script failed (code 1)')
      $dirOk = Join-Path $tmp 'probe-ok'; New-Item -ItemType Directory -Force (Join-Path $dirOk 'node_modules\typescript') | Out-Null; [IO.File]::WriteAllText((Join-Path $dirOk 'node_modules\typescript\package.json'), '{}')
      $dirBad = Join-Path $tmp 'probe-bad'; New-Item -ItemType Directory -Force (Join-Path $dirBad 'node_modules') | Out-Null
      cmd /c mklink /J "$(Join-Path $dirBad 'node_modules\typescript')" "$(Join-Path $tmp 'no-such-target')" 2>&1 | Out-Null
      $dirNone = Join-Path $tmp 'probe-none'; New-Item -ItemType Directory -Force $dirNone | Out-Null
      [pscustomobject]@{ measured = (Get-PushFailureEnvHit $measured); rust = (Get-PushFailureEnvHit $rust); real = (Get-PushFailureEnvHit $real); ok = (Test-LandToolchainRestricted @($dirOk)); bad = (Test-LandToolchainRestricted @($dirBad)); none = (Test-LandToolchainRestricted @($dirNone)) }
    }
    Check 'E1 the measured build-perf environment failure is classified env' ([bool]$e1.measured) ($e1 | ConvertTo-Json -Compress)
    Check 'E1 a tool the hook could not execute (xargs: rustfmt: Permission denied) is env' ([bool]$e1.rust) ($e1 | ConvertTo-Json -Compress)
    Check 'E1 a real hook verdict is NOT env' (-not $e1.real) ($e1 | ConvertTo-Json -Compress)
    Check 'E1 probe: a readable toolchain is fine, a dangling link is restricted, no link is nothing to judge' (-not $e1.ok -and [bool]$e1.bad -and -not $e1.none) ($e1 | ConvertTo-Json -Compress)
  }

  # ---- E4: a restricted caller whose OWN topic needs the toolchain is refused before it queues (exit 12) ---------
  Topic 'g1' 'packages/g1.ts'
  $q0 = @(JAll 'queued' | Where-Object { "$($_.resource)" -eq 'land:repo' }).Count
  $env:AGENTQ_SESSION = 's-g1'; $env:AGENTQ_TEST_TOOLCHAIN_RESTRICTED = 'os error 448 (test)'
  $o = @(& pwsh -NoProfile -File $Aq land -Branch g1 -Onto dev -Gate 'gate' -Purpose 'restricted caller, toolchain topic' 2>&1 | ForEach-Object { "$_" }) -join "`n"; $code = $LASTEXITCODE
  Remove-Item Env:\AGENTQ_TEST_TOOLCHAIN_RESTRICTED
  Check 'E4 refused before queueing with the environment code (exit 12), nothing pushed' ($code -eq 12 -and -not (DevHas 'packages/g1.ts') -and @(JAll 'queued' | Where-Object { "$($_.resource)" -eq 'land:repo' }).Count -eq $q0) "exit=$code :: $o"
  Check 'E4 ... never reported as a conflict, and the message says where to land it from' ($code -ne 5 -and $o -match 'toolchain' -and $o -match 'never disable') $o

  # ---- E2: a batch push that fails in the holder's ENVIRONMENT: exit 12, no bisect, absorbed topics unblamed ---
  #      (the holder's probe is off, so it absorbs a toolchain topic and only its PUSH can tell)
  Topic 'e1' 'docs/e1.md'; Topic 'e2' 'packages/e2.ts'; Topic 'e3' 'docs/e3.md'
  $j0 = @(JAll).Count
  $r = Run-Batch 'e' @(
    [pscustomobject]@{ branch = 'e1'; session = 's-e1'; env = "`$env:AGENTQ_TEST_TOOLCHAIN_RESTRICTED='os error 448 (test)'; `$env:AGENTQ_LAND_TOOLCHAIN_PROBE='0';" },
    [pscustomobject]@{ branch = 'e2'; session = 's-e2' },
    [pscustomobject]@{ branch = 'e3'; session = 's-e3' })
  $jn = @(JAll | Select-Object -Skip $j0)
  Check 'E2 fixture: the restricted holder really pushed a batch that failed in its environment' (@($jn | Where-Object { $_.event -in 'land-push-env', 'land-push-failed' }).Count -ge 1) (($jn | Where-Object { $_.event -like 'land-push*' } | ConvertTo-Json -Compress))
  Check 'E2 the environment failure is journaled land-push-env (exit 12), not land-push-failed' (@($jn | Where-Object { $_.event -eq 'land-push-env' }).Count -ge 1 -and -not @($jn | Where-Object { $_.event -eq 'land-push-failed' }).Count) (($jn | Where-Object { $_.event -like 'land-push*' } | ConvertTo-Json -Compress))
  Check 'E2 ... never bisected, never quarantined' (-not @($jn | Where-Object { $_.event -in 'land-gate-quarantined', 'land-bisect-budget' }).Count -and ($r.outs['e1'] -notmatch 'bisecting')) $r.outs['e1']
  Check 'E2 the absorbed toolchain topic is not blamed: it lands from its own session (exit 0)' ($r.codes['e2'] -eq 0 -and (DevHas 'packages/e2.ts')) "e2=$($r.codes['e2']) :: $($r.outs['e2'])"
  Check 'E2 ... and so does the other absorbed topic, and the holder''s own docs topic (retried alone)' ($r.codes['e3'] -eq 0 -and $r.codes['e1'] -eq 0 -and (DevHas 'docs/e3.md') -and (DevHas 'docs/e1.md')) "e1=$($r.codes['e1']) e3=$($r.codes['e3']) :: $($r.outs['e1'])"

  # ---- E3: a RESTRICTED holder does not absorb a toolchain topic; it lands from its own session --------------------
  Topic 'f1' 'docs/f1.md'; Topic 'f2' 'packages/f2.ts'; Topic 'f3' 'docs/f3.md'
  $j0 = @(JAll).Count
  $r = Run-Batch 'f' @(
    [pscustomobject]@{ branch = 'f1'; session = 's-f1'; env = "`$env:AGENTQ_TEST_TOOLCHAIN_RESTRICTED='os error 448 (test)';" },
    [pscustomobject]@{ branch = 'f2'; session = 's-f2' },
    [pscustomobject]@{ branch = 'f3'; session = 's-f3' })
  $jn = @(JAll | Select-Object -Skip $j0)
  Check 'E3 the restricted holder skipped the toolchain topic (land-batch-skip-env names f2)' (@($jn | Where-Object { $_.event -eq 'land-batch-skip-env' -and "$($_.branch)" -eq 'f2' }).Count -ge 1) (($jn | Where-Object { $_.event -like 'land-batch*' } | ConvertTo-Json -Compress))
  Check 'E3 ... no push failed in an environment, and all three topics landed (exit 0)' (-not @($jn | Where-Object { $_.event -in 'land-push-env', 'land-push-failed' }).Count -and $r.codes['f1'] -eq 0 -and $r.codes['f2'] -eq 0 -and $r.codes['f3'] -eq 0 -and (DevHas 'packages/f2.ts')) "f1=$($r.codes['f1']) f2=$($r.codes['f2']) f3=$($r.codes['f3']) :: $($r.outs['f1'])"

  # ---- B6: one absorbed member with a stale base is refused ALONE; the rest of the batch lands ------------------
  # r2 adds a line to x.txt and later removes it again; main gets the add as a pick in between. Landing r2's
  # remaining commit removes a line main gained after r2 forked - the guard's exact case. r1 and r3 are clean.
  Topic 'r1' 'r1.txt'
  git -C $src fetch -q origin 2>$null; git -C $src checkout -q -B r2 origin/dev
  [IO.File]::WriteAllText((Join-Path $src 'x.txt'), "x1`nx2`nshared`n"); git -C $src commit -qam 'r2 adds shared'
  $addSha = "$(git -C $src rev-parse HEAD)".Trim()
  [IO.File]::WriteAllText((Join-Path $src 'x.txt'), "x1`nx2`n"); [IO.File]::WriteAllText((Join-Path $src 'r2.txt'), "r2`n"); git -C $src add -A; git -C $src commit -qm 'r2 drops shared, adds r2'
  git -C $src push -q -f origin r2 2>$null
  git -C $src checkout -q -B dev origin/dev; git -C $src cherry-pick $addSha *> $null; git -C $src push -q origin dev 2>$null
  git -C $repo fetch -q origin 2>$null
  Topic 'r3' 'r3.txt'
  Check 'B6 fixture: main has the shared line r2 later removes' ((git --git-dir=$bare show dev:x.txt) -contains 'shared')
  $j0 = @(JAll).Count
  $r = Run-Batch 'r' @(
    [pscustomobject]@{ branch = 'r1'; session = 's-r1' },
    [pscustomobject]@{ branch = 'r2'; session = 's-r2' },
    [pscustomobject]@{ branch = 'r3'; session = 's-r3' })
  $rv = @(JAll 'land-revert-refused' | Select-Object -Last 1)
  Check 'B6 the stale member alone is refused (exit 7, with its own reason)' ($r.codes['r2'] -eq 7 -and $r.outs['r2'] -match 'revert') "r2=$($r.codes['r2']) :: $($r.outs['r2'])"
  Check 'B6 ... and the rest of the batch lands (exit 0)' ($r.codes['r1'] -eq 0 -and $r.codes['r3'] -eq 0 -and (DevHas 'r1.txt') -and (DevHas 'r3.txt') -and -not (DevHas 'r2.txt')) "r1=$($r.codes['r1']) r3=$($r.codes['r3']) :: $($r.outs['r1'])"
  Check 'B6 ... main kept the line the stale member would have removed' ((git --git-dir=$bare show dev:x.txt) -contains 'shared')
  Check 'B6 ... journaled with the offender and the topics that were kept' ($rv.Count -eq 1 -and @($rv[0].branches) -contains 'r2' -and @($rv[0].branches).Count -eq 1 -and @($rv[0].kept).Count -ge 1) ($rv | ConvertTo-Json -Compress)

  # ---- B5' (E5-E7): the repo declares landPushVerdictCheck; every land below runs in a RESTRICTED process --------
  $env:AGENTQ_CONFIG = $cfg2
  function Land-Restricted([string]$branch) {
    $env:AGENTQ_SESSION = "s-$branch"; $env:AGENTQ_TEST_TOOLCHAIN_RESTRICTED = 'os error 448 (test)'
    $out = @(& pwsh -NoProfile -File $Aq land -Branch $branch -Onto dev -Gate 'gate' -Purpose "restricted caller, toolchain topic $branch" 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $rc = $LASTEXITCODE
    Remove-Item Env:\AGENTQ_TEST_TOOLCHAIN_RESTRICTED
    [pscustomobject]@{ code = $rc; out = $out }
  }
  function JFor([string]$event, [string]$branch) { @(JAll $event | Where-Object { "$($_.branch)" -eq $branch -or @($_.paths) -contains $branch }) }

  # E5: deferred, not refused; the gate records the exact tree's verdict and the push proceeds on it
  $env:FAKE_GATE_VERDICT_DIR = $verdictDir
  Topic 'v5' 'packages/v5.ts'
  $l5 = Land-Restricted 'v5'
  $tree5 = "$(git --git-dir=$bare rev-parse 'dev^{tree}')".Trim()
  Check 'E5 a restricted toolchain land is not refused up front when the repo declares a verdict check (deferred, journaled)' (@(JFor 'land-push-env-deferred' 'v5').Count -eq 1 -and @(JFor 'land-push-env-refused' 'v5').Count -eq 0) "exit=$($l5.code) :: $($l5.out)"
  Check 'E5 ... it lands (exit 0) on the verdict recorded for the exact pushed tree' ($l5.code -eq 0 -and (DevHas 'packages/v5.ts') -and (Test-Path (Join-Path $verdictDir $tree5))) "exit=$($l5.code) tree=$tree5 :: $($l5.out)"
  Check 'E5 ... and the push that relied on it is journaled with that tree (land-push-env-verdict)' (@(JAll 'land-push-env-verdict' | Where-Object { "$($_.tree)" -eq $tree5 }).Count -eq 1 -and @(JFor 'land-push-env' 'v5').Count -eq 0) (@(JAll 'land-push-env-verdict') | ConvertTo-Json -Compress)

  # E6: the gate passes but records no verdict: nothing is pushed, exit 12 at the push, nobody blamed
  Remove-Item Env:\FAKE_GATE_VERDICT_DIR
  Topic 'v6' 'packages/v6.ts'
  $l6 = Land-Restricted 'v6'
  $r6 = @(JAll 'land-push-env-refused' | Where-Object { "$($_.phase)" -eq 'push' } | Select-Object -Last 1)
  Check 'E6 no verdict for the exact tree: refused AT THE PUSH (exit 12), nothing pushed' ($l6.code -eq 12 -and -not (DevHas 'packages/v6.ts') -and $r6.Count -eq 1) "exit=$($l6.code) :: $($l6.out)"
  Check 'E6 ... the hook never ran a doomed push, and the topic is neither quarantined nor blamed' (@(JFor 'land-push-env' 'v6').Count -eq 0 -and @(JFor 'land-gate-quarantined' 'v6').Count -eq 0 -and @(JFor 'land-push-failed' 'v6').Count -eq 0 -and $l6.out -match 'exact') $l6.out

  # E7: a tree already GREEN in the ledger but with no verdict is gated again (the gate records one), not skipped
  $env:FAKE_GATE_VERDICT_DIR = $verdictDir
  Topic 'v7' 'packages/v7.ts'
  $tree7 = "$(git -C $src rev-parse 'v7^{tree}')".Trim()
  $gf = Join-Path (Join-Path $env:AGENTQ_HOME 'green') 'repo.json'; New-Item -ItemType Directory -Force (Split-Path -Parent $gf) | Out-Null
  $gk = "$tree7|" + [BitConverter]::ToString([Security.Cryptography.SHA1]::HashData([Text.Encoding]::UTF8.GetBytes('gate'))).Replace('-', '').Substring(0, 12).ToLowerInvariant()
  $gj = if (Test-Path $gf) { Get-Content $gf -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
  $gj[$gk] = @{ at = [DateTime]::UtcNow.ToString('o'); sec = 1; where = 'seed'; by = 'test'; gate = 'gate' }
  $gj | ConvertTo-Json -Depth 4 | Set-Content $gf
  $g0 = @(Get-Content $env:FAKE_GATE_LOG -ErrorAction SilentlyContinue | Where-Object { $_ -match 'v7' }).Count
  $l7 = Land-Restricted 'v7'
  $g1 = @(Get-Content $env:FAKE_GATE_LOG -ErrorAction SilentlyContinue | Where-Object { $_ -match 'v7' }).Count
  Check 'E7 fixture: the land''s tree is the seeded green tree' ("$(git --git-dir=$bare rev-parse 'dev^{tree}')".Trim() -eq $tree7 -or -not (DevHas 'packages/v7.ts')) "tree7=$tree7"
  Check 'E7 a green tree with no exact-tree verdict is gated again, not skipped (journaled)' ($g1 -gt $g0 -and @(JAll 'land-gate-green-no-verdict' | Where-Object { "$($_.tree)" -eq $tree7 }).Count -eq 1 -and @(JAll 'land-gate-skipped-green' | Where-Object { "$($_.tree)" -eq $tree7 }).Count -eq 0) "gate runs $g0 -> $g1 :: $($l7.out)"
  Check 'E7 ... and it lands on the verdict that run recorded (exit 0)' ($l7.code -eq 0 -and (DevHas 'packages/v7.ts') -and @(JAll 'land-push-env-verdict' | Where-Object { "$($_.tree)" -eq $tree7 }).Count -eq 1) "exit=$($l7.code) :: $($l7.out)"
} finally {
  Pop-Location
  foreach ($p in $procs) { try { if (-not $p.HasExited) { $p.Kill($true) } } catch {} }
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_RUN_BUILD', 'FAKE_GATE_LOG', 'FAKE_GATE_HOLD', 'AGENTQ_LAND_NO_PREGATE', 'AGENTQ_TEST_TOOLCHAIN_RESTRICTED', 'FAKE_GATE_VERDICT_DIR', 'FAKE_VERDICT_DIR') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 500
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
