# Land waiters use config `landWaitMin`, not the generic -TimeoutMin default (60). On 2026-11-23 the 60-min
# default made the codai land queue advance only by expiry: 10 waiters "timed out after 60 min" in 90 min and
# re-queued at the back. Here landWaitMin=1 while a blocker holds the land: the waiter must give up after
# 1 min (proving the config, not 60, bounds the wait). The blocker's push then hands the pre-push hook the
# tree it gated (AGENTQ_LAND_GREEN_TREE/_GATE). Isolated in %TEMP%; ~75 s.
# `landRequeueMax: 0` keeps that single window explicit: the requeue-on-timeout behaviour has its own suite
# (test-land-reap.ps1), which would otherwise make this waiter land once the blocker released.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqlw-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'
$env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_RUN_BUILD = Join-Path $PSScriptRoot 'fake-gate.ps1'
$env:FAKE_GATE_LOG = Join-Path $tmp 'gates.log'
$env:FAKE_GATE_HOLD = Join-Path $tmp 'hold.flag'
New-Item -ItemType Directory -Force $tmp | Out-Null
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
# TASK 1 (2026-11-27): the land-batch cap default is 3, so one holder absorbs up to TWO waiters (two
# extra 43-suite gates fold into the holder's single gate). Pin the literal default AND prove an explicit
# config value still wins, by loading ONLY Get-LandBatchSize's definition out of agentq-v2.ps1 into this
# scope: Get-Config and Get-JournalFor are stubbed here, so no real config, journal or queue is touched.
$v2 = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-v2.ps1'
$v2t = $null; $v2e = $null
$v2ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $v2).Path, [ref]$v2t, [ref]$v2e)
$fnBat = $v2ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-LandBatchSize' }, $true)
if ($fnBat) {
  Invoke-Expression $fnBat.Extent.Text
  $script:CfgStub = @{}
  function Get-Config { return $script:CfgStub }
  function Get-JournalFor { param([hashtable]$e) return (Join-Path $tmp 'nojournal.jsonl') }
  Check 'batch cap source default is the literal 3' ($fnBat.Extent.Text -match 'else\s*\{\s*3\s*\}') 'literal not 3'
  Check 'batch cap default (no config key) is 3' ((Get-LandBatchSize 'r') -eq 3) "got=$((Get-LandBatchSize 'r'))"
  $script:CfgStub = @{ landBatchMax = 2 }
  Check 'batch cap explicit 2 wins over the default 3' ((Get-LandBatchSize 'r') -eq 2) "got=$((Get-LandBatchSize 'r'))"
  $script:CfgStub = @{ landBatchMax = 4 }
  Check 'batch cap explicit 4 wins over the default 3' ((Get-LandBatchSize 'r') -eq 4) "got=$((Get-LandBatchSize 'r'))"
} else {
  Check 'batch cap Get-LandBatchSize found in agentq-v2.ps1' $false 'function not found'
}
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config user.email t@t; git -C $repo config user.name t; git -C $repo config core.autocrlf false
Set-Content (Join-Path $repo 'a.txt') 'a'; git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"minFreeCommitGB":0,"landBatchMax":1,"landWaitMin":1,"landRequeueMax":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$tw = Join-Path $tmp 'topic'
git -C $repo worktree add -q --detach $tw origin/dev 2>$null
git -C $tw config user.email t@t; git -C $tw config user.name t; git -C $tw config core.autocrlf false
function Topic([string]$name, [string]$file) {
  git -C $tw checkout -q -B $name origin/dev
  Set-Content (Join-Path $tw $file) $name; git -C $tw add $file; git -C $tw commit -qm "topic $name"
  git -C $tw push -q origin $name 2>$null
  git -C $repo fetch -q origin 2>$null
}
# The land push tells the pre-push hook which tree just passed which gate (codai's hook skips its second
# `gate:platform` on that exact tree). The hook records what it was told and what it is pushing.
$hookLog = Join-Path $tmp 'prepush.log'
$hook = Join-Path $repo '.git\hooks\pre-push'
"#!/bin/sh`necho `"`$AGENTQ_LAND_GREEN_TREE|`$(git rev-parse 'HEAD^{tree}')|`$AGENTQ_LAND_GREEN_GATE`" >> '$($hookLog -replace '\\', '/')'`nexit 0`n" | Set-Content -NoNewline $hook
$procs = @()
try {
  Set-Content $env:FAKE_GATE_HOLD 'x'
  Topic 'blocker' 'blk.txt'; Topic 'w1' 'w1.txt'; Topic 'w2' 'w2.txt'
  $bOut = Join-Path $tmp 'blocker.out'
  $cmd = "`$env:AGENTQ_SESSION='s-blk'; Set-Location '$repo'; & pwsh -NoProfile -File '$Aq' land -Branch blocker -Onto dev -Gate 'gate' -Purpose 'land blocker' *> '$bOut'; exit `$LASTEXITCODE"
  $b = Start-Process pwsh -ArgumentList @('-NoProfile', '-Command', $cmd) -PassThru -WindowStyle Hidden
  $procs += $b
  # Readiness, not the property under test: the blocker's `agentq land` must reach its (held) gate before the waiter
  # starts. Measured 2026-12-26: on a box at 87 % CPU with ~180 pwsh processes the blocker needed more than the old
  # 60 s to get there - this suite took 290 s and this was its only red, while every check on the waiter and on the
  # blocker's own land passed. So the readiness budget is the suite's own bound for the blocker (240 s, 'blocker still
  # lands' below), and a blocker that EXITS before its gate fails at once, with its output: a real fault, not load.
  for ($i = 0; $i -lt 480 -and -not $b.HasExited -and -not (Select-String -LiteralPath $env:FAKE_GATE_LOG -Pattern 'blocker' -Quiet -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
  $atGate = [bool](Select-String -LiteralPath $env:FAKE_GATE_LOG -Pattern 'blocker' -Quiet -ErrorAction SilentlyContinue)
  Check 'blocker holds the land gate' $atGate $(if ($b.HasExited) { "the blocker exited ($($b.ExitCode)) before its gate: $(Get-Content $bOut -Raw -ErrorAction SilentlyContinue)" } else { "not at its gate after $([int]($i / 2)) s" })
  $env:AGENTQ_SESSION = 's-w1'
  Push-Location $repo
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $o = @(& pwsh -NoProfile -File $Aq land -Branch w1 -Onto dev -Gate 'gate' -Purpose 'land w1' 2>&1 | ForEach-Object { "$_" }) -join "`n"
  $code = $LASTEXITCODE; $sw.Stop()
  Pop-Location
  Check 'waiter exits 3 (wait timeout)' ($code -eq 3) "code=$code $o"
  Check 'timeout names landWaitMin=1' ($o -match 'after 1 min') $o
  Check 'gave up near 1 min, not 60' ($sw.Elapsed.TotalSeconds -ge 55 -and $sw.Elapsed.TotalSeconds -lt 300) "$($sw.Elapsed.TotalSeconds)s"
  Remove-Item $env:FAKE_GATE_HOLD -Force
  Check 'blocker still lands' ($b.WaitForExit(240000) -and $b.ExitCode -eq 0) (Get-Content $bOut -Raw -ErrorAction SilentlyContinue)
  $h = @(Get-Content $hookLog -ErrorAction SilentlyContinue)
  $parts = if ($h.Count) { $h[-1].Split('|') } else { @('', '', '') }
  Check 'pre-push told the gated tree' ($h.Count -ge 1 -and $parts[0] -and $parts[0] -eq $parts[1]) ($h -join ' / ')
  Check 'pre-push told the gate command' ($parts[2] -eq 'gate') ($h -join ' / ')

  # A REJECTED push must journal the HOOK's own verdict, not only the last lines of its output: measured
  # 2026-11-29, 21 of the 131 codai `land-push-failed` reasons in 7 days were EMPTY because a build-perf
  # failure ends in a blank tail, so nothing named the failing step (agentq Get-PushFailureVerdict).
  "#!/bin/sh`necho `"x build finished, nothing to report`"`necho `"pre-push failed: an artifact this push builds is over its size budget`"`necho `"last noise line`"`nexit 1`n" | Set-Content -NoNewline $hook
  $env:AGENTQ_SESSION = 's-w2'
  Push-Location $repo
  $o2 = @(& pwsh -NoProfile -File $Aq land -Branch w2 -Onto dev -Gate 'gate' -Purpose 'land w2' 2>&1 | ForEach-Object { "$_" }) -join "`n"
  $code2 = $LASTEXITCODE
  Pop-Location
  Check 'a hook-rejected push exits 7' ($code2 -eq 7) "code=$code2 $o2"
  $pf = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue |
      ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } |
      Where-Object { $_ -and $_.event -eq 'land-push-failed' })
  $pr = if ($pf.Count) { "$($pf[-1].reason)" } else { '' }
  Check 'land-push-failed carries the hook verdict first' ($pf.Count -ge 1 -and $pr -match 'an artifact this push builds is over its size') $pr
  Check 'land-push-failed still carries the output tail after it' ($pf.Count -ge 1 -and $pr -match 'last noise line') $pr
} finally {
  foreach ($p in $procs) { if (-not $p.HasExited) { try { $p.Kill($true) } catch {} } }
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
