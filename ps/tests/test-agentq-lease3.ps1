# ADR 0003 W1-3: lease activity beyond the slot (live tickets, running jobs, session/-LeaseId calls)
# and lease-loss notices to the owning session; slot prep, including hollow pnpm slots (ADR 0027: node_modules
# cloned from a donor slot, prep pinned to this machine, never a silent ready). Isolated in %TEMP%.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aql3-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
# dead-owner idle 1 min, max idle 5 min -> easy to make stale by ageing the .hb
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function ReadOr([string]$p) { if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { [IO.File]::ReadAllText($p) } else { '' } }
function Age($leaseJson, [int]$min) {
  $hb = "$leaseJson.hb"; [IO.File]::SetLastWriteTimeUtc($hb, [DateTime]::UtcNow.AddMinutes(-$min))
  $l = Get-Content $leaseJson -Raw | ConvertFrom-Json; $l.created = [DateTime]::UtcNow.AddMinutes(-$min - 5).ToString('o'); $l.pid = 999999; $l.procStart = $null
  [IO.File]::WriteAllText($leaseJson, ($l | ConvertTo-Json -Compress))
  # make the slot's git index look old too (Get-SlotGitActivity)
  $gd = ((Get-Content (Join-Path $l.path '.git') -Raw) -replace '^gitdir:\s*', '').Trim()
  foreach ($n in 'index', 'HEAD', 'logs\HEAD') { $p = Join-Path $gd $n; if (Test-Path $p) { [IO.File]::SetLastWriteTimeUtc($p, [DateTime]::UtcNow.AddMinutes(-$min)) } }
}

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
Push-Location $repo
try {
  # 1 an idle lease with a dead owner is stale ...
  $env:AGENTQ_SESSION = 'owner-A'
  $o = AQ lease -Purpose 'work A' -Json; $la = $o | Select-Object -Last 1 | ConvertFrom-Json
  $lf = Join-Path $env:AGENTQ_HOME "leases\repo\$($la.slot).json"
  Age $lf 30
  $env:AGENTQ_SESSION = 'someone-else'
  $st = AQ status -Json | ConvertFrom-Json
  $mine = @($st.leases | Where-Object { $_.leaseId -eq $la.leaseId })
  Check '1 idle dead-owner lease is stale' ($mine.Count -eq 1 -and $mine[0].stale) ($st | ConvertTo-Json -Depth 4)

  # 2 ... but a RUNNING job whose cwd is inside the slot keeps it alive
  $jd = Join-Path $env:AGENTQ_HOME 'jobs'; New-Item -ItemType Directory -Force $jd | Out-Null
  $sleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -WindowStyle Hidden -PassThru
  $jid = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + '-t001'
  $log = Join-Path $tmp 'job.log'; 'x' | Set-Content $log
  @{ id = $jid; state = 'running'; pid = $sleeper.Id; cwd = $la.path; command = 'pnpm test'; log = $log } | ConvertTo-Json | Set-Content (Join-Path $jd "$jid.json")
  $st = AQ status -Json | ConvertFrom-Json
  $mine = @($st.leases | Where-Object { $_.leaseId -eq $la.leaseId })
  Check '2 running job in slot -> not stale' ($mine.Count -eq 1 -and -not $mine[0].stale) ($mine | ConvertTo-Json)
  Stop-Process -Id $sleeper.Id -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $jd "$jid.json")

  # 3 a running job that only MENTIONS the slot path in its command also counts
  $sleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -WindowStyle Hidden -PassThru
  @{ id = $jid; state = 'running'; pid = $sleeper.Id; cwd = $tmp; command = "pwsh -File gate.ps1 -Root $($la.path)"; log = $log } | ConvertTo-Json | Set-Content (Join-Path $jd "$jid.json")
  $st = AQ status -Json | ConvertFrom-Json
  $mine = @($st.leases | Where-Object { $_.leaseId -eq $la.leaseId })
  Check '3 job naming the slot -> not stale' ($mine.Count -eq 1 -and -not $mine[0].stale)
  Stop-Process -Id $sleeper.Id -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path $jd "$jid.json")

  # 4 any agentq call from the owner session (outside the slot) renews it
  Age $lf 30
  $env:AGENTQ_SESSION = 'owner-A'
  $null = AQ note -Message 'still working, from the main clone'
  $env:AGENTQ_SESSION = 'someone-else'
  $st = AQ status -Json | ConvertFrom-Json
  $mine = @($st.leases | Where-Object { $_.leaseId -eq $la.leaseId })
  Check '4 owner-session call renews' ($mine.Count -eq 1 -and -not $mine[0].stale -and $mine[0].idleMin -lt 2) ($mine | ConvertTo-Json)

  # 5 renew -LeaseId from anywhere
  Age $lf 30
  $o = AQ renew -LeaseId $la.leaseId
  Check '5 renew -LeaseId' ($o -match 'renewed') $o

  # 6 expiry writes a notice for the owner; the owner's next call prints it once; status lists the loss
  Age $lf 30
  $o = AQ sweep
  Check '6 swept' ($o -match 'expired repo/') $o
  $env:AGENTQ_SESSION = 'owner-A'
  $o = AQ note -Message 'hello'
  Check '6 owner sees NOTICE' ($o -match "NOTICE your lease $($la.leaseId)") $o
  $o = AQ note -Message 'again'
  Check '6 notice shown once' ($o -notmatch 'NOTICE') $o
  $o = AQ status
  Check '6 status lists the loss' ($o -match 'LEASES LOST') $o

  # 7 slot prep: repo hook scripts/slot-prep.ps1 runs on lease; result in .agentq-prep.json
  [IO.Directory]::CreateDirectory("$repo\scripts") | Out-Null
  [IO.File]::WriteAllText("$repo\scripts\slot-prep.ps1", 'param($Worktree, $Main) [IO.File]::WriteAllText((Join-Path $Worktree "prepped.txt"), $Main); exit 0')
  git -C $repo add -A; git -C $repo commit -qm prep; git -C $repo push -q origin main 2>$null
  $env:AGENTQ_SESSION = 'prep-B'
  $o = AQ lease -Purpose 'prep test' -Json; $lb = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  Check '7 slot-prep hook ran' ((Test-Path (Join-Path $lb.path 'prepped.txt'))) $o
  $ps = Get-Content (Join-Path $env:AGENTQ_HOME "prep\repo--$($lb.slot).json") -Raw | ConvertFrom-Json
  Check '7 slot stays clean (no prep file in the tree)' (-not (git -C $lb.path status --porcelain | Where-Object { $_ -notmatch 'prepped.txt' }))
  Check '7 prep state ready' ($ps.ready -and ($ps.steps -join ' ') -match 'slot-prep.ps1 rc=0') ($ps | ConvertTo-Json)
  # 8 failing hook -> lease still granted, slot marked not ready, journal slot-prep-failed
  [IO.File]::WriteAllText("$repo\scripts\slot-prep.ps1", 'param($Worktree, $Main) "boom"; exit 7')
  git -C $repo add -A; git -C $repo commit -qm prep2; git -C $repo push -q origin main 2>$null
  $o = AQ unlease -Repo $lb.path -LeaseId $lb.leaseId
  $o = AQ lease -Purpose 'prep fail' -Json; $lc = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  Check '8 lease granted despite prep failure' ($code -eq 0 -and $lc.leaseId) $o
  Check '8 warning printed' ($o -match 'not ready') $o
  Check '8 journal slot-prep-failed' ((Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Raw) -match 'slot-prep-failed')
  # 9 stale index.lock in a reused slot is removed and the lease succeeds
  $null = AQ unlease -Repo $lc.path -LeaseId $lc.leaseId
  $gd = ((Get-Content (Join-Path $lc.path '.git') -Raw) -replace '^gitdir:\s*', '').Trim()
  $lock = Join-Path $gd 'index.lock'; [IO.File]::WriteAllText($lock, ''); [IO.File]::SetLastWriteTimeUtc($lock, [DateTime]::UtcNow.AddMinutes(-10))
  $o = AQ lease -Slot $lc.slot -Purpose 'after lock' -Json
  Check '9 stale index.lock cleared, lease ok' ($code -eq 0 -and -not (Test-Path $lock)) $o
  $l9 = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  $null = AQ unlease -Repo $l9.path -LeaseId $l9.leaseId

  # 10-13 HOLLOW pnpm slots (ADR 0027, 2026-12-26): 12 of 28 codai slots had no node_modules because slot prep's install
  # ran in the cloud, an agent process cannot run pnpm (os error 448), and the prep record still said ready. A hollow slot
  # now gets the node_modules of a DONOR slot with the same lockfile - files hard-linked, links recreated with the donor's
  # own targets, the absolute donor paths in pnpm's state files and .bin shims rewritten - and prep never runs in the cloud.
  $prepWhere = Join-Path $env:AGENTQ_HOME 'prep-where.txt'
  [IO.File]::WriteAllText("$repo\scripts\slot-prep.ps1", 'param($Worktree, $Main) [IO.File]::WriteAllText((Join-Path $env:AGENTQ_HOME "prep-where.txt"), "where=$env:AGENTQ_WHERE"); exit 0')
  $lockText = "lockfileVersion: '9.0'`n`nimporters:`n`n  .: {}`n`n  packages/a: {}`n`npackages: {}`n"
  [IO.File]::WriteAllText("$repo\pnpm-lock.yaml", $lockText)
  [IO.Directory]::CreateDirectory("$repo\packages\a") | Out-Null
  [IO.File]::WriteAllText("$repo\packages\a\package.json", '{"name":"a"}')
  [IO.File]::WriteAllText("$repo\.gitignore", "node_modules`n")
  git -C $repo add -A; git -C $repo commit -qm 'pnpm fixture'; git -C $repo push -q origin main 2>$null
  # the donor: a leased slot holding a fake pnpm layout (real dirs/files under .pnpm, relative symlinks, state files and a
  # .bin shim that name the donor's own absolute path)
  $env:AGENTQ_SESSION = 'donor-C'
  $o = AQ lease -Purpose 'donor' -Json; $ldn = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  $dn = $ldn.path; $dnEsc = $dn.Replace('\', '\\')
  $pkgDir = Join-Path $dn 'node_modules\.pnpm\pkg@1.0.0\node_modules\pkg'
  [IO.Directory]::CreateDirectory($pkgDir) | Out-Null
  [IO.File]::WriteAllText((Join-Path $pkgDir 'index.js'), 'module.exports = 1')
  [IO.File]::WriteAllText((Join-Path $dn 'node_modules\.pnpm\lock.yaml'), "lockfileVersion: '9.0'`nimporters:`n  .: {}`n  packages/a: {}`n")
  [IO.Directory]::CreateDirectory((Join-Path $dn 'node_modules\.bin')) | Out-Null
  [IO.File]::WriteAllText((Join-Path $dn 'node_modules\.bin\pkg.CMD'), "@SET `"NODE_PATH=$dn\node_modules\.pnpm\node_modules`"`r`n")
  [IO.File]::WriteAllText((Join-Path $dn 'node_modules\.pnpm-workspace-state-v1.json'), "{`"projects`":{`"$dnEsc`":{},`"$dnEsc\\packages\\a`":{}}}")
  $null = New-Item -ItemType SymbolicLink -Path (Join-Path $dn 'node_modules\pkg') -Target '.pnpm\pkg@1.0.0\node_modules\pkg'
  [IO.Directory]::CreateDirectory((Join-Path $dn 'packages\a\node_modules')) | Out-Null
  $null = New-Item -ItemType SymbolicLink -Path (Join-Path $dn 'packages\a\node_modules\pkg') -Target '..\..\..\node_modules\.pnpm\pkg@1.0.0\node_modules\pkg'
  [IO.File]::WriteAllText((Join-Path $dn 'node_modules\.modules.yaml'), "{`"virtualStoreDir`": `"$dnEsc\\node_modules\\.pnpm`"}")
  $donorModules = [IO.File]::ReadAllText((Join-Path $dn 'node_modules\.modules.yaml'))
  # 10 the hollow slot is cloned from the donor before its prep script runs, and the prep is pinned to this machine
  $env:AGENTQ_SESSION = 'hollow-D'
  Remove-Item -LiteralPath $prepWhere -ErrorAction SilentlyContinue
  $o = AQ lease -Purpose 'hollow' -Json; $lh = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  $hp = $lh.path; $hpEsc = $hp.Replace('\', '\\')
  Check '10 lease granted' ($code -eq 0 -and $lh.leaseId -and $hp -ne $dn) $o
  Check '10 hollow slot got node_modules from the donor' (Test-Path -LiteralPath (Join-Path $hp 'node_modules\.modules.yaml')) $o
  $lk = Get-Item -LiteralPath (Join-Path $hp 'node_modules\pkg') -Force -ErrorAction SilentlyContinue
  Check '10 a link keeps the donor''s own relative target' ($lk -and "$($lk.LinkType)" -eq 'SymbolicLink' -and "$($lk.Target)" -eq '.pnpm\pkg@1.0.0\node_modules\pkg') "$($lk.LinkType) -> $($lk.Target)"
  $lk2 = Get-Item -LiteralPath (Join-Path $hp 'packages\a\node_modules\pkg') -Force -ErrorAction SilentlyContinue
  Check '10 an importer''s node_modules is cloned too' ($lk2 -and "$($lk2.LinkType)" -eq 'SymbolicLink' -and "$($lk2.Target)" -eq '..\..\..\node_modules\.pnpm\pkg@1.0.0\node_modules\pkg') "$($lk2.LinkType) -> $($lk2.Target)"
  $hf = Get-Item -LiteralPath (Join-Path $hp 'node_modules\.pnpm\pkg@1.0.0\node_modules\pkg\index.js') -ErrorAction SilentlyContinue
  Check '10 a package file is a hard link of the donor''s (no copy)' ($hf -and "$($hf.LinkType)" -eq 'HardLink' -and (ReadOr $hf.FullName) -eq 'module.exports = 1') "$($hf.LinkType)"
  $hm = ReadOr (Join-Path $hp 'node_modules\.modules.yaml')
  $hb = ReadOr (Join-Path $hp 'node_modules\.bin\pkg.CMD')
  $hw = ReadOr (Join-Path $hp 'node_modules\.pnpm-workspace-state-v1.json')
  Check '10 pnpm state files and .bin shims name the slot, not the donor' ($hm.Contains($hpEsc) -and -not $hm.Contains($dnEsc) -and $hb.Contains($hp) -and -not $hb.Contains($dn) -and $hw.Contains("$hpEsc\\packages\\a") -and -not $hw.Contains($dnEsc)) "modules=$hm bin=$hb state=$hw"
  Check '10 the prep script ran pinned to this machine (AGENTQ_WHERE=local)' ((ReadOr $prepWhere) -eq 'where=local') (ReadOr $prepWhere)
  $ps = Get-Content (Join-Path $env:AGENTQ_HOME "prep\repo--$($lh.slot).json") -Raw | ConvertFrom-Json
  Check '10 prep record ready, the step names the donor' ($ps.ready -and ($ps.steps -join ' ') -match "cloned node_modules from $([regex]::Escape($ldn.slot))") ($ps | ConvertTo-Json)
  Check '10 journal slot-prep-cloned' ((Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Raw) -match '"event":"slot-prep-cloned"')
  Check '10 slot stays clean (no clone marker, nothing untracked)' (-not (git -C $hp status --porcelain) -and -not (Test-Path -LiteralPath (Join-Path $hp 'node_modules\.agentq-clone-incomplete'))) "$(git -C $hp status --porcelain)"
  $dl = Get-Item -LiteralPath (Join-Path $dn 'node_modules\pkg') -Force
  Check '10 the donor is untouched' ([IO.File]::ReadAllText((Join-Path $dn 'node_modules\.modules.yaml')) -eq $donorModules -and "$($dl.Target)" -eq '.pnpm\pkg@1.0.0\node_modules\pkg' -and [IO.File]::ReadAllText((Join-Path $pkgDir 'index.js')) -eq 'module.exports = 1')
  $null = AQ unlease -Repo $hp -LeaseId $lh.leaseId
  # 11 no donor with this lockfile: the slot stays hollow and the record says so (never a silent ready)
  foreach ($nmDir in (Join-Path $hp 'node_modules'), (Join-Path $hp 'packages\a\node_modules')) { if (Test-Path -LiteralPath $nmDir) { [IO.Directory]::Delete($nmDir, $true) } }
  [IO.File]::WriteAllText((Join-Path $dn 'pnpm-lock.yaml'), "$lockText# the donor moved on`n")
  $o = AQ lease -Slot $lh.slot -Purpose 'hollow, no donor' -Json; $lh2 = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  $ps = Get-Content (Join-Path $env:AGENTQ_HOME "prep\repo--$($lh2.slot).json") -Raw | ConvertFrom-Json
  Check '11 no donor -> no node_modules, not ready, says why' (-not (Test-Path -LiteralPath (Join-Path $hp 'node_modules')) -and -not $ps.ready -and ($ps.steps -join ' ') -match 'no node_modules' -and $o -match 'not ready') ($ps | ConvertTo-Json)
  Check '11 journal slot-prep-failed names the missing node_modules' ((Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Raw) -match 'slot-prep-failed[^\n]*no node_modules|no node_modules[^\n]*slot-prep-failed')
  $null = AQ unlease -Repo $hp -LeaseId $lh2.leaseId
  # 12 a donor whose install is INCOMPLETE (its current lockfile lacks an importer) is not a donor
  git -C $dn checkout -q -- pnpm-lock.yaml
  [IO.File]::WriteAllText((Join-Path $dn 'node_modules\.pnpm\lock.yaml'), "lockfileVersion: '9.0'`nimporters:`n  .: {}`n")
  $o = AQ lease -Slot $lh.slot -Purpose 'hollow, partial donor' -Json; $lh3 = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  $ps = Get-Content (Join-Path $env:AGENTQ_HOME "prep\repo--$($lh3.slot).json") -Raw | ConvertFrom-Json
  Check '12 a partial install is never cloned' (-not (Test-Path -LiteralPath (Join-Path $hp 'node_modules')) -and -not $ps.ready) ($ps | ConvertTo-Json)
  $null = AQ unlease -Repo $hp -LeaseId $lh3.leaseId
  # 13 without a repo script the generic install runs ON THIS MACHINE (-Where local), even with cloudDefaultWhere=cloud
  git -C $repo rm -q scripts/slot-prep.ps1; git -C $repo commit -qm 'no repo prep'; git -C $repo push -q origin main 2>$null
  $fakeBin = Join-Path $tmp 'fakebin'; [IO.Directory]::CreateDirectory($fakeBin) | Out-Null
  [IO.File]::WriteAllText((Join-Path $fakeBin 'pnpm.cmd'), "@echo %* > `"$tmp\fake-pnpm.txt`"`r`n@exit /b 1`r`n")
  $cfgObj = Get-Content $cfg -Raw | ConvertFrom-Json; $cfgObj | Add-Member cloudDefaultWhere 'cloud' -Force; $cfgObj | Add-Member cloudWorkspaces ([pscustomobject]@{ repo = 'nowhere' }) -Force
  $cfgObj | ConvertTo-Json -Depth 5 | Set-Content $cfg
  $oldPath = $env:PATH; $env:PATH = "$fakeBin;$env:PATH"
  # the cloud tool is a stub that 'succeeds' doing nothing - exactly what a cloud slot-prep install did for the local slot
  $stub = Join-Path $tmp 'cloud-stub.ps1'; [IO.File]::WriteAllText($stub, "Add-Content -LiteralPath '$tmp\cloud-stub.txt' -Value (`$args -join ' '); exit 0")
  $env:AGENTQ_CLOUD_TOOL = $stub
  try { $o = AQ lease -Slot $lh.slot -Purpose 'generic prep' -Json } finally { $env:PATH = $oldPath; Remove-Item Env:AGENTQ_CLOUD_TOOL -ErrorAction SilentlyContinue }
  $lh4 = ($o -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1) | ConvertFrom-Json
  $pl = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | Where-Object { $_ -match '"event":"placement"' -and $_ -match 'slot prep repo/' } | Select-Object -Last 1)
  Check '13 generic slot-prep install is placed local' ($pl.Count -and $pl[0] -match '"where":"local"' -and $pl[0] -match '-Where local') "$pl"
  Check '13 the local install really ran (fake pnpm called, nothing sent to the cloud)' ((Test-Path "$tmp\fake-pnpm.txt") -and [IO.File]::ReadAllText("$tmp\fake-pnpm.txt") -match 'install --frozen-lockfile' -and -not (Test-Path "$tmp\cloud-stub.txt")) "$o"
  if ($lh4) { $null = AQ unlease -Repo $lh4.path -LeaseId $lh4.leaseId }
  $null = AQ unlease -Repo $dn -LeaseId $ldn.leaseId
} finally { Pop-Location; Get-Process pwsh -ErrorAction SilentlyContinue | Out-Null; Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
