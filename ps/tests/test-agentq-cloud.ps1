# Placement tests for `agentq run -Where local|cloud|auto` (devcloud F2, DC-037). Offline: the cloud
# tool is a stub (AGENTQ_CLOUD_TOOL) that records its args and exits with a chosen code.
param([string]$Aq)
$ErrorActionPreference = 'Stop'
if (-not $Aq) { $Aq = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq.ps1' }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("agentq-cloud-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$env:AGENTQ_HOME = Join-Path $tmp 'coord'; $env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_SESSION = 'cloudtest'
Remove-Item Env:AGENTQ_WHERE -ErrorAction SilentlyContinue
$cfgFile = Join-Path $tmp 'agentq-config.json'
@{ machineCap = 1; quickBurst = 0; agingMin = 0; idleYieldMin = 0; minFreeCommitGB = 0; cloudWorkspaces = @{ repo = 'wsrepo' }; cloudAutoMinSec = 240 } | ConvertTo-Json | Set-Content $cfgFile
$env:AGENTQ_CONFIG = $cfgFile
$stub = Join-Path $tmp 'stub.ps1'; $rec = Join-Path $tmp 'stub.log'
@"
`$a = @(`$args); Add-Content -LiteralPath '$rec' -Value (`$a -join ' ')
exit ([int]`$(if (`$env:STUB_EXIT) { `$env:STUB_EXIT } else { 0 }))
"@ | Set-Content $stub
$env:AGENTQ_CLOUD_TOOL = $stub
$repo = Join-Path $tmp 'repo'; $other = Join-Path $tmp 'other'
foreach ($r in $repo, $other) {
  New-Item -ItemType Directory -Force $r | Out-Null
  git -C $r init -q -b main; git -C $r config user.email t@t; git -C $r config user.name t
  Set-Content (Join-Path $r 'a.txt') 'a'; git -C $r add a.txt; git -C $r commit -qm init
}
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail"; $script:fail++ } }
$J = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
function Journal { @(Get-Content $J -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json }) }
function Calls { @(Get-Content $rec -ErrorAction SilentlyContinue) }
function Run([string]$dir, [string[]]$extra, [string]$cmd = 'pnpm typecheck') {
  $a = @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'build', '-Purpose', 'cloudtest', '-MinFreeGB', '0', '-TimeoutMin', '1', '-Repo', $dir) + $extra + @('--') + ($cmd -split ' ')
  & pwsh @a 2>$null | Out-Null; $LASTEXITCODE
}
$localCmd = 'pwsh -NoProfile -Command exit 0'

# 1. default (no -Where, no env) stays local: the stub is never called.
$rc = Run $repo @() $localCmd
Check 'default runs local' ($rc -eq 0 -and (Calls).Count -eq 0) "rc=$rc calls=$((Calls).Count)"

# 2. -Where cloud delegates to the tool with -Ws from config and the command after --; exit propagates.
$env:STUB_EXIT = '7'
$rc = Run $repo @('-Where', 'cloud', '-Lane', 'gate') 'pnpm --filter x typecheck'
Remove-Item Env:STUB_EXIT
$c = (Calls) | Select-Object -Last 1
Check 'cloud delegates with ws + command' ("$c" -match '-Ws wsrepo' -and "$c" -match '-- pnpm --filter x typecheck' -and "$c" -match '-Lane gate') "$c"
Check 'cloud exit code propagates' ($rc -eq 7) "rc=$rc"
Check 'cloud run takes no local ticket' (@(Journal | Where-Object { $_.event -eq 'start' -and $_.purpose -eq 'cloudtest' }).Count -eq 1) ''
Check 'placement journaled' (@(Journal | Where-Object { $_.event -eq 'placement' -and $_.where -eq 'cloud' -and $_.ws -eq 'wsrepo' }).Count -eq 1) ''

# 3. -Where cloud for a repo without a workspace is an error (no silent local fallback).
$n = (Calls).Count
$rc = Run $other @('-Where', 'cloud') 'pnpm typecheck'
Check 'cloud without workspace refuses' ($rc -ne 0 -and (Calls).Count -eq $n) "rc=$rc"

# 4. auto: machine free + no history -> local; repo without workspace -> local.
$rc = Run $repo @('-Where', 'auto') $localCmd
Check 'auto with free machine stays local' ($rc -eq 0 -and (Calls).Count -eq $n) "rc=$rc"
$rc = Run $other @('-Where', 'auto') $localCmd
Check 'auto without workspace stays local' ($rc -eq 0 -and (Calls).Count -eq $n) "rc=$rc"

# 5. auto: build:machine full (cap 1 held by a sleeper in the other repo) -> cloud.
$h = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'build', '-Purpose', 'holder', '-MinFreeGB', '0', '-Repo', $other, '--', 'pwsh', '-NoProfile', '-Command', 'Start-Sleep -Seconds 20') -PassThru -WindowStyle Hidden
$mq = Join-Path $env:AGENTQ_HOME 'queues\build_machine'
$t = 0; while ($t -lt 80 -and -not @(Get-ChildItem $mq -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } | Where-Object { $_.held }).Count) { Start-Sleep -Milliseconds 250; $t++ }
$rc = Run $repo @('-Where', 'auto') 'pnpm typecheck'
Check 'auto with full machine goes cloud' ($rc -eq 0 -and (Calls).Count -eq $n + 1) "rc=$rc calls=$((Calls).Count)"
Check 'auto reason names the full machine' (@(Journal | Where-Object { $_.event -eq 'placement' -and "$($_.reason)" -match 'build:machine full' }).Count -ge 1) ''

# 6. AGENTQ_WHERE=local opts out even while the machine is full (runs/queues locally -> no stub call).
$env:AGENTQ_WHERE = 'local'
$n = (Calls).Count
$rc = Run $repo @() $localCmd
Remove-Item Env:AGENTQ_WHERE
Check 'AGENTQ_WHERE=local opts out' ($rc -eq 0 -and (Calls).Count -eq $n) "rc=$rc"
Stop-Process -Id $h.Id -Force -ErrorAction SilentlyContinue

# 7. auto: a non-build kind (e2e) stays local even with history; long typecheck history -> cloud.
$now = [DateTime]::UtcNow.ToString('o')
1..3 | ForEach-Object { Add-Content $J (@{ ts = $now; event = 'done'; resource = 'build:repo,build:machine'; repo = 'repo'; kind = 'typecheck'; lane = 'gate'; holdSec = 600; waitSec = 1 } | ConvertTo-Json -Compress) }
Start-Sleep -Seconds 1
$n = (Calls).Count
$rc = Run $repo @('-Where', 'auto') 'pnpm typecheck'
Check 'auto with slow local history goes cloud' ($rc -eq 0 -and (Calls).Count -eq $n + 1) "rc=$rc"
$rc = Run $repo @('-Where', 'auto') 'pwsh -NoProfile -Command exit 0 # playwright'
Check 'auto keeps e2e local' ($rc -eq 0 -and (Calls).Count -eq $n + 1) "rc=$rc"

# 8. metrics count cloud-done rows and resume stats.
Add-Content $J (@{ ts = $now; event = 'cloud-done'; resource = 'cloud:wsrepo'; repo = 'repo'; kind = 'cloud'; lane = 'gate'; holdSec = 12.5; waitSec = 3; resumeSec = 9.5; exit = 0 } | ConvertTo-Json -Compress)
$m = (& pwsh -NoProfile -File $Aq metrics -Hours 1) -join "`n"
Check 'metrics show cloud row' ($m -match 'cloud:wsrepo') ''
Check 'metrics show resume p50' ($m -match 'resumes=1 resumeP50=9.5s') ($m -split "`n" | Select-Object -Last 1)

# 9. circuit breaker: tool exit 4 (nothing submitted) -> the command runs locally, rc 0.
$env:STUB_EXIT = '4'
$n = (Calls).Count
$rc = Run $repo @('-Where', 'cloud') $localCmd
Check 'exit 4 falls back to local' ($rc -eq 0 -and (Calls).Count -eq $n + 1) "rc=$rc"
Check 'fallback journaled' (@(Journal | Where-Object { $_.event -eq 'placement' -and $_.resource -eq 'cloud-fallback' }).Count -eq 1) ''
# 9b. AGENTQ_CLOUD_STRICT=1 keeps the failure visible.
$env:AGENTQ_CLOUD_STRICT = '1'
$rc = Run $repo @('-Where', 'cloud') $localCmd
Remove-Item Env:AGENTQ_CLOUD_STRICT
Check 'strict mode propagates exit 4' ($rc -eq 4) "rc=$rc"
Remove-Item Env:STUB_EXIT
# 9c. an unexpired cloud-down record places locally without calling the tool; an expired one is ignored.
$dd = Join-Path $env:AGENTQ_HOME 'cloud-down'; New-Item -ItemType Directory -Force $dd | Out-Null
@{ ws = 'wsrepo'; since = [DateTime]::UtcNow.ToString('o'); until = [DateTime]::UtcNow.AddMinutes(10).ToString('o'); reason = 'test' } | ConvertTo-Json | Set-Content (Join-Path $dd 'wsrepo.json')
$n = (Calls).Count
$rc = Run $repo @('-Where', 'cloud') $localCmd
Check 'cloud-down skips the tool' ($rc -eq 0 -and (Calls).Count -eq $n) "rc=$rc calls=$((Calls).Count)"
@{ ws = 'wsrepo'; since = [DateTime]::UtcNow.AddMinutes(-30).ToString('o'); until = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); reason = 'old' } | ConvertTo-Json | Set-Content (Join-Path $dd 'wsrepo.json')
$rc = Run $repo @('-Where', 'cloud') $localCmd
Check 'expired cloud-down is ignored' ((Calls).Count -eq $n + 1 -and -not (Test-Path (Join-Path $dd 'wsrepo.json'))) "calls=$((Calls).Count)"

# 10. DC-063: explicit -Ws overrides the repo mapping; agentq-cloud reads cloudRegistry from config
# (an unknown workspace is exit 2 = usage, a registered one reaches the network step).
$rc = Run $repo @('-Where', 'cloud', '-Ws', 'vitals-win') 'cargo test -p vitals-core'
Check 'explicit -Ws wins over mapping' ("$((Calls) | Select-Object -Last 1)" -match '-Ws vitals-win .*-- cargo test -p vitals-core') "$((Calls) | Select-Object -Last 1)"
$real = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-cloud.ps1'
$cfg2 = Join-Path ([IO.Path]::GetTempPath()) "aq-reg-$PID.json"
@{ cloudRegistry = @{ 'zz-ws' = @{ project = 'p-none'; zone = 'z-none' } } } | ConvertTo-Json -Depth 4 | Set-Content $cfg2
$env:AGENTQ_CONFIG = $cfg2
$o = (& pwsh -NoProfile -File $real -Ws 'unknown-ws' -Purpose regtest -- echo 2>&1) -join ' '
Check 'unknown workspace is usage error' ($LASTEXITCODE -eq 2 -and $o -match 'zz-ws' -and $o -match 'vitals-win') $o
Remove-Item $cfg2 -ErrorAction SilentlyContinue

# 11. AGENTQPARALLELLANES20261125: a repo may map to SEVERAL workspaces, so two lanes that must
# not share a machine stop serialising behind one VM. The lane comes from the command line, then
# from the cloudLaneWorkspaces pin, then round-robin by session; a workspace with no
# cloudRegistry entry is never a candidate, and a STRING mapping keeps behaving exactly as before.
function RunOut([string]$dir, [string[]]$extra, [string]$cmd) {
  $a = @('-NoProfile', '-File', $Aq, 'run', '-Resource', 'build', '-Purpose', 'cloudtest', '-MinFreeGB', '0', '-TimeoutMin', '1', '-Repo', $dir) + $extra + @('--') + ($cmd -split ' ')
  ((& pwsh @a 2>&1) -join "`n")
}
# The hash is re-stated here on purpose: the guarantee is "the same session and lane always pick
# the same workspace, and two lanes of one session diverge when their keys do". A test that only
# demanded "not always equal" would pass or fail with the parity of whatever names it happened to
# use, which is how a flaky test gets written.
function Expected-Ws([string]$session, [string]$lane, [string[]]$pool) {
  $key = "$session|$lane"; $h = 0
  foreach ($ch in $key.ToCharArray()) { $h = ($h * 31 + [int]$ch) % 1000003 }
  $pool[$h % $pool.Count]
}
$cfg3 = Join-Path ([IO.Path]::GetTempPath()) "aq-multi-$PID.json"
@{
  machineCap = 1; quickBurst = 0; agingMin = 0; idleYieldMin = 0; minFreeCommitGB = 0
  cloudWorkspaces     = @{ repo = @('pair-a', 'pair-b'); other = 'solo-ws' }
  cloudLaneWorkspaces = @{ repo = @{ rust = 'pair-a'; android = 'pair-b' } }
  cloudRegistry       = @{ 'pair-a' = @{ project = 'p'; zone = 'z' }; 'pair-b' = @{ project = 'p'; zone = 'z2' } }
} | ConvertTo-Json -Depth 6 | Set-Content $cfg3
$env:AGENTQ_CONFIG = $cfg3

$rc = Run $repo @('-Where', 'cloud') 'pwsh -NoProfile -File scripts/verify.ps1 -Lane rust -Where local'
Check 'array + a rust pin picks the pinned workspace' ("$((Calls) | Select-Object -Last 1)" -match '-Ws pair-a ') "$((Calls) | Select-Object -Last 1)"
$rc = Run $repo @('-Where', 'cloud') 'pwsh -NoProfile -File scripts/verify.ps1 -Lane android -Where local'
Check 'array + an android pin picks the other workspace' ("$((Calls) | Select-Object -Last 1)" -match '-Ws pair-b ') "$((Calls) | Select-Object -Last 1)"

# Two lanes with no pin must still diverge. The lanes are chosen by the test so that their keys do
# differ, rather than hoping two plausible names happen to land on different workspaces.
$lanes = 1..8 | ForEach-Object { "probe$_" }
$probeA = $null; $probeB = $null
foreach ($l in $lanes) {
  foreach ($m in $lanes) {
    if ($m -eq $l) { continue }
    if ((Expected-Ws 'cloudtest' $m @('pair-a', 'pair-b')) -ne (Expected-Ws 'cloudtest' $l @('pair-a', 'pair-b'))) { $probeA = $l; $probeB = $m; break }
  }
  if ($probeA) { break }
}
$wantA = Expected-Ws 'cloudtest' $probeA @('pair-a', 'pair-b')
$gotA = RunOut $repo @('-Where', 'cloud') "pwsh -NoProfile -File scripts/verify.ps1 -Lane $probeA -Where local"
$gotB = RunOut $repo @('-Where', 'cloud') "pwsh -NoProfile -File scripts/verify.ps1 -Lane $probeB -Where local"
$wsA = if ($gotA -match 'placement cloud:(pair-[ab])') { $Matches[1] } else { '' }
$wsB = if ($gotB -match 'placement cloud:(pair-[ab])') { $Matches[1] } else { '' }
Check 'an unpinned lane uses the workspace the documented hash predicts' ($wsA -eq $wantA) "lane=$probeA got=$wsA want=$wantA"
# The placement line stringifies, so an array would still read as its first element there. What the
# tool receives is the contract that matters, and `-Ws X Y` is not a workspace.
$lastA = "$((Calls) | Select-Object -Last 1)"
Check 'an unpinned lane passes exactly one workspace to the tool' ($lastA -match '-Ws pair-[ab] -Purpose') $lastA
Check 'two unpinned lanes of one session diverge' ($wsA -and $wsB -and $wsA -ne $wsB) "a=${probeA}:$wsA b=${probeB}:$wsB"

# A string mapping is untouched by all of this, and an unregistered sibling is not a candidate.
$rc = Run $other @('-Where', 'cloud') 'pnpm typecheck'
Check 'a string mapping still picks that one workspace' ("$((Calls) | Select-Object -Last 1)" -match '-Ws solo-ws ') "$((Calls) | Select-Object -Last 1)"
@{ machineCap = 1; minFreeCommitGB = 0; cloudWorkspaces = @{ repo = @('ghost-ws', 'pair-a') }; cloudRegistry = @{ 'pair-a' = @{ project = 'p'; zone = 'z' } } } | ConvertTo-Json -Depth 6 | Set-Content $cfg3
$env:AGENTQ_CONFIG = $cfg3
$rc = Run $repo @('-Where', 'cloud') 'pnpm typecheck'
Check 'an unregistered workspace is never picked' ("$((Calls) | Select-Object -Last 1)" -match '-Ws pair-a ') "$((Calls) | Select-Object -Last 1)"
Remove-Item $cfg3 -ErrorAction SilentlyContinue

# 7. The cloud heartbeat. Waiting for a remote job prints nothing for tens of minutes while the runner on
# the VM works, and a supervisor that judges liveness by output+CPU reads that as a hang: on 2026-11-28 an
# 86-minute silent wait held the cap-1 verify:agentq resource and blocked every land behind it. The line
# format is pinned by evaluating the real function out of the file; the wiring is pinned by requiring the
# knob, the gate and the call, so removing any of them fails here.
$acPath = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-cloud.ps1'
$acTxt = Get-Content -LiteralPath $acPath -Raw
$fn = [regex]::Match($acTxt, '(?ms)^function Get-CloudBeatLine.*?\r?\n\}')
Check 'cloud heartbeat function is defined' $fn.Success ''
if ($fn.Success) {
  . ([scriptblock]::Create($fn.Value))
  # 3.26, not a midpoint: .NET formats a midpoint to even, so 3.25 renders "3.2" and asserting "3.3"
  # would pin a rounding mode rather than the format. The decimals are also asserted with a DOT, which
  # is the point: `-f`/N1 follow the host culture and a ro-RO host prints "12,5".
  $beat = Get-CloudBeatLine -JobId 'job-1' -WaitMin 12.5 -QuietSec 173 -PrintedKB 3.26 -DeadlineUtc ([datetime]::Parse('2026-11-29T00:30:00Z').ToUniversalTime())
  Check 'cloud heartbeat line names the job, the wait and the silence' `
    (($beat -match 'job-1 still in flight') -and ($beat -match 'queued 12\.5 min ago') -and ($beat -match 'silent 173s') -and ($beat -match '3\.3 KB streamed') -and ($beat -match 'deadline \d\d:\d\d:\d\dZ')) $beat
  Check 'cloud heartbeat is wired into the wait loop' `
    (($acTxt -match 'AGENTQ_CLOUD_BEAT_SEC') -and ($acTxt -match '\$beatSec -gt 0 -and') -and ($acTxt -match 'Out-Line \(Get-CloudBeatLine -JobId')) ''
}


# 7b. The delta-patch decision. A land submits its pre-gate to the cloud FIVE times, and each submit built
# the working-tree patch over the whole repo even when the tree was clean and the patch was provably empty
# (the proposal measured 3.59 s clean in an 18 671-file repo). The decision is a PURE helper now, so the
# suite drives the PRODUCTION text (a rename fails here) and mutation-checks that the NEW branch can go red
# - a test that cannot fail pins nothing.
$patchPath = Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-cloud.ps1'
$patchTxt = Get-Content -LiteralPath $patchPath -Raw
$pTok = $null; $pErr = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($patchTxt, [ref]$pTok, [ref]$pErr)
Check 'agentq-cloud.ps1 parses (no syntax errors)' (@($pErr).Count -eq 0) ("errors: " + (@($pErr) | ForEach-Object { $_.Message } | Select-Object -First 3))
$mClean = [regex]::Match($patchTxt, '(?ms)^function Test-PorcelainClean.*?\r?\n\}')
$mDec = [regex]::Match($patchTxt, '(?ms)^function Get-PatchDecision.*?\r?\n\}')
Check 'Test-PorcelainClean is defined in agentq-cloud.ps1' $mClean.Success ''
Check 'Get-PatchDecision is defined in agentq-cloud.ps1' $mDec.Success ''
if ($mClean.Success) { . ([scriptblock]::Create($mClean.Value)) }
if ($mDec.Success) { . ([scriptblock]::Create($mDec.Value)) }
if (-not (Get-Command Test-PorcelainClean -ErrorAction SilentlyContinue)) {
  Write-Host "$([math]::Max($fail, 1)) FAILED (the delta-decision helpers are not in $patchPath)"
  exit 1
}

# the porcelain predicate: empty / whitespace = clean; any real status line = dirty (untracked included)
Check 'porcelain empty is clean' (Test-PorcelainClean @()) ''
Check 'porcelain of only blank lines is clean' (Test-PorcelainClean @('', '   ')) ''
Check 'porcelain with a tracked change is dirty' (-not (Test-PorcelainClean @(' M a.txt'))) ''
Check 'porcelain with an untracked file is dirty' (-not (Test-PorcelainClean @('?? new.txt'))) ''
Check 'porcelain null is clean' (Test-PorcelainClean $null) ''

# the decision: the NEW branch (clean tree -> skip) and the EXISTING one (dirty -> build)
$dClean = Get-PatchDecision -RepoClean $true
Check 'THE NEW BRANCH: a clean tree skips the patch build' ($dClean.build -eq $false -and $dClean.reason -eq 'clean-tree') ($dClean | ConvertTo-Json -Compress)
$dDirty = Get-PatchDecision -RepoClean $false
Check 'a dirty tree builds the patch (unchanged)' ($dDirty.build -eq $true -and $dDirty.reason -eq 'dirty-tree') ''
$dNo = Get-PatchDecision -NoPatch $true -RepoClean $false
Check '-NoPatch still skips (unchanged)' ($dNo.build -eq $false -and $dNo.reason -eq 'nopatch') ''
Check '-NoPatch wins even on a clean tree' ((Get-PatchDecision -NoPatch $true -RepoClean $true).reason -eq 'nopatch') ''

# mutation: the assertions must be able to FAIL
$mutClean = $mClean.Value -replace '-eq 0', '-ne 0'
Check 'mutation changed Test-PorcelainClean' ($mutClean -ne $mClean.Value)
if ($mutClean -ne $mClean.Value) {
  . ([scriptblock]::Create($mutClean))
  Check 'mutant caught (empty porcelain no longer clean)' (-not (Test-PorcelainClean @()))
  . ([scriptblock]::Create($mClean.Value))   # restore
}
$mutDec = $mDec.Value -replace 'build = \$false; reason = ''clean-tree''', 'build = $true; reason = ''clean-tree'''
Check 'mutation changed Get-PatchDecision' ($mutDec -ne $mDec.Value)
if ($mutDec -ne $mDec.Value) {
  . ([scriptblock]::Create($mutDec))
  Check 'mutant caught (a clean tree now builds)' ((Get-PatchDecision -RepoClean $true).build -eq $true)
  . ([scriptblock]::Create($mDec.Value))     # restore
}

# wiring a pure extract cannot see: the porcelain read is off the shared index, and the skip is wired
Check 'the submit path reads porcelain with --no-optional-locks' ($patchTxt -match 'git --no-optional-locks -C \$top status --porcelain') ''
Check 'the submit path calls Get-PatchDecision' ($patchTxt -match 'Get-PatchDecision -NoPatch \$NoPatch -RepoClean') ''
Check 'the skip prints one line with the existing [agentq-cloud] patch shape' ($patchTxt -match '\[agentq-cloud\] patch none \(clean tree; git status --porcelain empty, build skipped\)') ''
Check 'the build still emits its original patch line' ($patchTxt -match "\[agentq-cloud\] patch \{0\}") ''

# 12. The 2026-12-05 exit-64 tax: with `cloudDefaultWhere: cloud` a command naming this Windows machine
# (`pwsh -File 'C:\Users\...\deploy-clean.ps1'`) was uploaded to the Linux pool, refused with 64 and only
# then run here. Such a command now stays local without calling the tool; a 64 for any other command is
# remembered, so the identical next run skips the round-trip; an explicit -Where cloud still tries.
$cfg3 = Join-Path $tmp 'cfg-default-cloud.json'
@{ machineCap = 1; quickBurst = 0; agingMin = 0; idleYieldMin = 0; minFreeCommitGB = 0; cloudWorkspaces = @{ repo = 'wsrepo' }; cloudDefaultWhere = 'cloud' } | ConvertTo-Json | Set-Content $cfg3
$env:AGENTQ_CONFIG = $cfg3
Remove-Item (Join-Path $env:AGENTQ_HOME 'cloud-down') -Recurse -Force -ErrorAction SilentlyContinue
$env:STUB_EXIT = '64'
$n = (Calls).Count
$rc = Run $repo @() 'pwsh -NoProfile -Command exit 0 # C:\Users\x\.copilot\hooks\deploy-clean.ps1'
Check 'default cloud keeps a Windows-path command local (no upload)' ($rc -eq 0 -and (Calls).Count -eq $n) "rc=$rc calls=$((Calls).Count)"
$rc = Run $repo @() 'pwsh -NoProfile -Command exit 0 # gradlew.bat'
Check 'default cloud keeps a .bat command local' ($rc -eq 0 -and (Calls).Count -eq $n) "rc=$rc calls=$((Calls).Count)"
$rc = Run $repo @() 'pwsh -NoProfile -Command exit 0 # https://example.com/x'
Check 'a URL is not a Windows path (still goes cloud, 64 falls back)' ($rc -eq 0 -and (Calls).Count -eq $n + 1) "rc=$rc calls=$((Calls).Count)"
$rc = Run $repo @() 'pwsh -NoProfile -Command exit 0 # https://example.com/x'
Check 'a refused (64) command is not re-uploaded by the default' ($rc -eq 0 -and (Calls).Count -eq $n + 1) "rc=$rc calls=$((Calls).Count)"
Check 'the refusal is recorded under cloud-refused' (@(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'cloud-refused') -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 1) ''
$rc = Run $repo @('-Where', 'cloud') 'pwsh -NoProfile -Command exit 0 # https://example.com/x'
Check 'explicit -Where cloud ignores the refusal cache' ($rc -eq 0 -and (Calls).Count -eq $n + 2) "rc=$rc calls=$((Calls).Count)"
$rc = Run $repo @('-Where', 'cloud') 'pwsh -NoProfile -Command exit 0 # C:\x\deploy.ps1'
Check 'explicit -Where cloud still sends a Windows-path command' ((Calls).Count -eq $n + 3) "rc=$rc calls=$((Calls).Count)"
$refN = @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'cloud-refused') -Filter '*.json').Count
$env:STUB_EXIT = '7'
$rc = Run $repo @() 'pwsh -NoProfile -Command exit 0 # other'
Check 'a real remote failure is not cached and still propagates' ($rc -eq 7 -and @(Get-ChildItem (Join-Path $env:AGENTQ_HOME 'cloud-refused') -Filter '*.json').Count -eq $refN) "rc=$rc"
Remove-Item Env:STUB_EXIT

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_CONFIG, Env:AGENTQ_SESSION, Env:AGENTQ_CLOUD_TOOL -ErrorAction SilentlyContinue
if ($fail) { Write-Host "$fail FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
