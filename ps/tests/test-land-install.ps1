# CS-56 (2026-11-19): `agentq land` installs the merged lockfile in the LAND slot before the gate.
# Without it a land that changes a lockfile pushes a tree whose node_modules are stale; only the
# pre-push typecheck notices, with type errors that look like code errors (brivio 2026-11-18/19:
# stripe 23.0.0 in the land slot vs 23.1.0 in the branch -> TS2322 on the ApiVersion literal, while the
# land gate ran 103/103 green because it does not typecheck).
# Isolated in %TEMP%; a fake `pnpm` on PATH records the cwd and argv it is called with.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqli-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_FLAKES = '1'; $env:AGENTQ_NO_POSTLAND = '1'; $env:AGENTQ_LAND_BATCH = '0'
$env:AGENTQ_LAND_NO_PREGATE = '1'
$env:AGENTQ_SESSION = 'test-li'
$env:AGENTQ_RUN_BUILD = Join-Path $PSScriptRoot 'fake-gate.ps1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null

# A fake pnpm earlier on PATH: records "<cwd> :: <argv>" per call. Exits 0, or 7 when FAKE_PNPM_FAIL=1, or - when
# FAKE_PNPM_448=1 - prints pnpm's own bootstrap failure under Windows RedirectionGuard and exits 1 (EB3, 2026-12-25).
$fakebin = Join-Path $tmp 'fakebin'; New-Item -ItemType Directory -Force $fakebin | Out-Null
$env:FAKE_PNPM_LOG = Join-Path $tmp 'pnpm.log'
$cmd = @('@echo off', 'echo %CD% :: %*>>"%FAKE_PNPM_LOG%"', 'if "%FAKE_PNPM_448%"=="1" goto blocked', 'if "%FAKE_PNPM_FAIL%"=="1" exit /b 7', 'exit /b 0',
  ':blocked', 'echo ERR_PNPM_PACKAGE_MANAGER_INSPECT_OPTIONAL_DEPENDENCY Failed to inspect optional dependency: The path cannot be traversed because it contains an untrusted mount point. ^(os error 448^) 1>&2', 'exit /b 1')
[IO.File]::WriteAllLines((Join-Path $fakebin 'pnpm.cmd'), $cmd)
$env:PATH = "$fakebin;$env:PATH"
Remove-Item Env:FAKE_PNPM_FAIL, Env:FAKE_PNPM_448, Env:FAKE_GATE_ATTEST -ErrorAction SilentlyContinue

$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name  $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Journal { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json }) }
function Ev([string]$name) { @(Journal | Where-Object { $_.event -eq $name }) }
function PnpmCalls { if (Test-Path $env:FAKE_PNPM_LOG) { @(Get-Content $env:FAKE_PNPM_LOG | Where-Object { $_ -match 'install' }) } else { @() } }
function Remote([string]$f) { git -C $repo fetch -q origin 2>$null; (git -C $repo show "origin/dev:$f" 2>$null) -join '' }
function Tip { (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0] }

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config core.autocrlf false
Set-Content (Join-Path $repo 'pnpm-lock.yaml') 'lockfileVersion: 9'
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
$repoName = Split-Path -Leaf $repo
$cfg = Join-Path $tmp 'cfg.json'
# -Declared: config landInstallInGate.<repo> = true (F3: the repo's gate installs the exact lockfile itself)
function Set-Cfg([switch]$Declared) {
  $extra = if ($Declared) { ",`"landInstallInGate`":{`"$repoName`":true}" } else { '' }
  "{`"taskSlotsPerRepo`":12,`"taskSlotsMachine`":14,`"minFreeCommitGB`":0,`"landGate`":{`"$repoName`":`"pnpm land:gate`"}$extra}" | Set-Content $cfg
}
Set-Cfg
$env:AGENTQ_CONFIG = $cfg
# F3 (ADR 0024 section 2): the land slot's install stamp, {lockfiles: {path: blob}, at, session, cmd}, or $null
function Stamp {
  $ls = Join-Path $env:CODAI_WT_ROOT "$repoName\land"
  if (-not (Test-Path $ls)) { return $null }
  $rel = "$(git -C $ls rev-parse --git-path agentq-deps.json 2>$null)".Trim()
  $f = if ([IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $ls $rel }
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  Get-Content -LiteralPath $f -Raw | ConvertFrom-Json -AsHashtable
}
function StampBlob { $s = Stamp; if ($s -and $s['lockfiles']) { "$($s['lockfiles']['pnpm-lock.yaml'])" } else { '' } }
function MainBlob { git -C $repo fetch -q origin 2>$null; "$(git -C $repo rev-parse 'origin/dev:pnpm-lock.yaml' 2>$null)".Trim() }

function Slot([string]$branch) {
  Push-Location $repo
  # One session per slot: the suite models DIFFERENT agents leasing (ADR 0012 refuses a second plain
  # task lease from the same session in one repo), so each lease gets its own session id.
  $prev = $env:AGENTQ_SESSION
  try {
    $env:AGENTQ_SESSION = "li-$branch"
    $o = AQ lease -Purpose "work $branch" -Branch $branch -Ref origin/dev -Json
  } finally { $env:AGENTQ_SESSION = $prev; Pop-Location }
  $l = $o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1 | ConvertFrom-Json
  git -C $l.path config core.autocrlf false
  $l
}
function Commit($l, [hashtable]$files, [string]$branch) {
  foreach ($k in $files.Keys) { Set-Content (Join-Path $l.path $k) $files[$k] }
  git -C $l.path add -A; git -C $l.path commit -qm "topic $branch"
  git -C $l.path push -q origin $branch 2>$null
}
function LandFrom([string]$dir, [string[]]$more) { Push-Location $dir; try { AQ @(@('land', '-Onto', 'dev', '-TimeoutMin', '5') + $more) } finally { Pop-Location } }

try {
  # 1. a topic that changes pnpm-lock.yaml: the land installs the merged lockfile IN THE LAND SLOT
  $l1 = Slot 'i1'; Commit $l1 @{ 'i1.txt' = 'i1'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# bumped" } 'i1'
  $o = LandFrom $l1.path @('-Branch', 'i1', '-Purpose', 'land i1')
  Check '1 land exits 0 and lands' ($code -eq 0 -and (Remote 'i1.txt') -eq 'i1') $o
  $calls = PnpmCalls
  Check '1 pnpm install --frozen-lockfile --prefer-offline was run' (@($calls | Where-Object { $_ -match 'install --frozen-lockfile --prefer-offline' }).Count -ge 1) ($calls -join ' ~ ')
  Check '1 it ran in the LAND slot, not the task slot' (@($calls | Where-Object { $_ -match '\\land :: install' }).Count -ge 1) ($calls -join ' ~ ')
  Check '1 journal land-install + land-install-ok' (@(Ev 'land-install').Count -eq 1 -and @(Ev 'land-install-ok').Count -eq 1)
  Check '1 the slot is back on its branch' ((git -C $l1.path symbolic-ref --short HEAD) -eq 'i1')

  # 2. a topic that changes no lockfile: no install at all (zero cost)
  $calls0 = @(PnpmCalls).Count
  $l2 = Slot 'i2'; Commit $l2 @{ 'i2.txt' = 'i2' } 'i2'
  $o = LandFrom $l2.path @('-Branch', 'i2', '-Purpose', 'land i2')
  Check '2 lands' ($code -eq 0 -and (Remote 'i2.txt') -eq 'i2') $o
  Check '2 no install when the lockfile did not change' (@(PnpmCalls).Count -eq $calls0 -and @(Ev 'land-install').Count -eq 1) ("$(@(PnpmCalls).Count) vs $calls0")

  # 3. an install that FAILS aborts the land (exit 10) and pushes nothing
  $before = Tip
  $l3 = Slot 'i3'; Commit $l3 @{ 'i3.txt' = 'i3'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# fail" } 'i3'
  $env:FAKE_PNPM_FAIL = '1'
  $o = LandFrom $l3.path @('-Branch', 'i3', '-Purpose', 'land i3')
  Check '3 a failing install -> exit 10' ($code -eq 10) "$code :: $o"
  Check '3 nothing pushed' ((Tip) -eq $before)
  Check '3 journal land-install-failed, no land-install-ok' (@(Ev 'land-install-failed').Count -ge 1 -and @(Ev 'land-install-ok').Count -eq 1)
  Remove-Item Env:FAKE_PNPM_FAIL -ErrorAction SilentlyContinue

  # 4. AGENTQ_NO_LAND_INSTALL=1 opts out (and the land still works)
  $env:AGENTQ_NO_LAND_INSTALL = '1'
  $l4 = Slot 'i4'; Commit $l4 @{ 'i4.txt' = 'i4'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# optout" } 'i4'
  $n = @(PnpmCalls).Count
  $ni = @(Ev 'land-install').Count
  $stamp4 = StampBlob
  $o = LandFrom $l4.path @('-Branch', 'i4', '-Purpose', 'land i4')
  Check '4 lands with the escape hatch' ($code -eq 0 -and (Remote 'i4.txt') -eq 'i4') $o
  Check '4 no install with AGENTQ_NO_LAND_INSTALL=1' (@(PnpmCalls).Count -eq $n -and @(Ev 'land-install').Count -eq $ni) "$(@(PnpmCalls).Count)/$n installs, $(@(Ev 'land-install').Count)/$ni journal"
  Check '4 F3: the opt-out leaves the install stamp STALE (it still names the last installed lockfile)' ($stamp4 -and (StampBlob) -eq $stamp4 -and (StampBlob) -ne (MainBlob)) "stamp before=$stamp4 after=$(StampBlob) main=$(MainBlob)"
  Remove-Item Env:AGENTQ_NO_LAND_INSTALL -ErrorAction SilentlyContinue

  # ---- F3 (2026-12-25, coordinator ba444d3f; ADR 0024 section 2): install on a STAMP, not on the topic's diff ----
  # 5. the stamp is stale (4's opt-out): a topic that changes NO lockfile still gets the install - the lag is fixed
  #    whatever caused it - and the stamp then names main's lockfile
  $n5 = @(PnpmCalls).Count
  $l5 = Slot 'i5'; Commit $l5 @{ 'i5.txt' = 'i5' } 'i5'
  $o = LandFrom $l5.path @('-Branch', 'i5', '-Purpose', 'land i5')
  Check '5 lands' ($code -eq 0 -and (Remote 'i5.txt') -eq 'i5') $o
  Check '5 a stale stamp installs although the topic changed no lockfile' (@(PnpmCalls).Count -eq $n5 + 1) "$(@(PnpmCalls).Count) vs $n5"
  Check '5 the stamp now names the installed lockfile' ((StampBlob) -and (StampBlob) -eq (MainBlob)) "stamp=$(StampBlob) main=$(MainBlob)"

  # 6. a fresh stamp: no install
  $n6 = @(PnpmCalls).Count
  $l6 = Slot 'i6'; Commit $l6 @{ 'i6.txt' = 'i6' } 'i6'
  $o = LandFrom $l6.path @('-Branch', 'i6', '-Purpose', 'land i6')
  Check '6 lands with no install (the stamp matches)' ($code -eq 0 -and (Remote 'i6.txt') -eq 'i6' -and @(PnpmCalls).Count -eq $n6) "$code installs $(@(PnpmCalls).Count) vs $n6 :: $o"

  # 7. pnpm cannot START here (os error 448), the repo DECLARES landInstallInGate, and the gate ran in the cloud and
  #    attested the exact tree: the land proceeds, journalled, and the stamp is NOT advanced (the next unrestricted
  #    land resyncs)
  Set-Cfg -Declared
  $env:FAKE_PNPM_448 = '1'; $env:FAKE_GATE_ATTEST = '1'
  $stamp7 = StampBlob
  $l7 = Slot 'i7'; Commit $l7 @{ 'i7.txt' = 'i7'; 'pnpm-lock.yaml' = "lockfileVersion: 9`n# blocked" } 'i7'
  $o = LandFrom $l7.path @('-Branch', 'i7', '-Purpose', 'land i7')
  Check '7 448 + declared + a cloud-attested gate -> lands' ($code -eq 0 -and (Remote 'i7.txt') -eq 'i7') "$code :: $o"
  Check '7 journal land-install-envblocked' (@(Ev 'land-install-envblocked').Count -eq 1) "events=$(@(Ev 'land-install-envblocked').Count)"
  Check '7 the stamp is NOT advanced' ((StampBlob) -eq $stamp7 -and (StampBlob) -ne (MainBlob)) "stamp before=$stamp7 after=$(StampBlob) main=$(MainBlob)"
  Remove-Item Env:FAKE_GATE_ATTEST -ErrorAction SilentlyContinue

  # 8. the same 448 with the gate run LOCALLY (no cloud attest): a gate on stale deps proves nothing -> exit 10,
  #    nothing pushed, and the topic is NOT quarantined (it is the environment, not the topic)
  $before8 = Tip
  $l8 = Slot 'i8'; Commit $l8 @{ 'i8.txt' = 'i8' } 'i8'
  $o = LandFrom $l8.path @('-Branch', 'i8', '-Purpose', 'land i8')
  Check '8 448 + declared + a LOCAL gate -> exit 10' ($code -eq 10) "$code :: $o"
  Check '8 nothing pushed' ((Tip) -eq $before8)
  Check '8 journal land-deps-stale-local-gate, no quarantine' (@(Ev 'land-deps-stale-local-gate').Count -eq 1 -and @(Ev 'land-gate-quarantined').Count -eq 0) "stale-local=$(@(Ev 'land-deps-stale-local-gate').Count) quarantined=$(@(Ev 'land-gate-quarantined').Count)"

  # 9. the same 448 in a repo that does NOT declare landInstallInGate: exit 10 as before
  Set-Cfg
  $env:FAKE_GATE_ATTEST = '1'
  $before9 = Tip
  $o = LandFrom $l8.path @('-Branch', 'i8', '-Purpose', 'land i8 undeclared')
  Check '9 448 + undeclared -> exit 10' ($code -eq 10) "$code :: $o"
  Check '9 nothing pushed' ((Tip) -eq $before9)
  Remove-Item Env:FAKE_PNPM_448 -ErrorAction SilentlyContinue

  # 10. a failure WITHOUT the 448 signature in a declared repo: exit 10 - only an environment block is skipped
  Set-Cfg -Declared
  $env:FAKE_PNPM_FAIL = '1'
  $before10 = Tip
  $o = LandFrom $l8.path @('-Branch', 'i8', '-Purpose', 'land i8 non-448')
  Check '10 non-448 failure + declared -> exit 10' ($code -eq 10) "$code :: $o"
  Check '10 nothing pushed' ((Tip) -eq $before10)
  Remove-Item Env:FAKE_PNPM_FAIL, Env:FAKE_GATE_ATTEST -ErrorAction SilentlyContinue
  Set-Cfg

  if ($fail) { Write-Host "FAIL land install suite ($fail)" -ForegroundColor Red; exit 1 }
  Write-Host "PASS land install suite"
  exit 0
} finally {
  Remove-Item Env:FAKE_PNPM_FAIL, Env:FAKE_PNPM_448, Env:FAKE_GATE_ATTEST, Env:AGENTQ_NO_LAND_INSTALL -ErrorAction SilentlyContinue
  if (-not $env:AGENTQ_KEEP_TMP) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
