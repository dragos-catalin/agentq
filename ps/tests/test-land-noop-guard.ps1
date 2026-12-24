# 2026-12-11: `agentq land` must REFUSE a silent no-op. When the picks apply NO change (HEAD stays
# == origin/<onto> after the cherry-picks), `git push HEAD:$Onto` is an "Everything up-to-date" no-op
# that exits 0, so the land reported "landed <branch> @ <main sha>" and REAPED the branch while main
# never moved - a silent loss of the topic's content (measured twice on 2026-12-11, codai). The guard
# Test-LandNoop (engine) refuses it: exit 11, nothing pushed, branch NOT reaped, journal land-noop-refused.
# Fixture A reproduces the no-op (a topic whose change is already in main through a DIFFERENT commit, so
# --cherry-pick KEEPS the pick but the cherry-pick lands empty). Fixture B is the control (a real change
# must still land). C unit-tests the predicate and KILLS the mutation (swap -eq for -ne).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$engine = Join-Path $PSScriptRoot '..\bin\agentq-v2.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqnoop-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_SESSION = 'test-NOOP'
$cfg = Join-Path $tmp 'cfg.json'
New-Item -ItemType Directory -Force $tmp | Out-Null
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function New-Fx([string]$n) {
  $bare = Join-Path $tmp "$n.git"; $repo = Join-Path $tmp $n
  git init -q --bare -b main $bare
  git init -q -b main $repo
  git -C $repo config user.email t@t; git -C $repo config user.name t; git -C $repo config core.autocrlf false
  git -C $repo remote add origin $bare
  @{ bare = $bare; repo = $repo }
}
function GitAt([string]$r, [string[]]$a) { & git -C $r @a 2>&1 | Out-Null; if ($LASTEXITCODE) { throw "git $($a -join ' ') in $r failed" } }
function Bare-Tip($f) { "$(& git --git-dir $f.bare rev-parse main)".Trim() }

# ---- A: MUST REFUSE - the no-op. main gets T's exact change through a DIFFERENT commit (it also prepends
# a line), so the patch-id differs and --cherry-pick KEEPS the pick, but the cherry-pick onto main is empty.
$fa = New-Fx 'fa'; $ra = $fa.repo
Set-Content (Join-Path $ra 'f.ts') "l1`nl2`nl3"
GitAt $ra @('add','-A'); GitAt $ra @('commit','-qm','base (l1,l2,l3)')
$SA = "$(& git -C $ra rev-parse HEAD)".Trim()
GitAt $ra @('push','-q','-u','origin','main')
Set-Content (Join-Path $ra 'f.ts') "l0`nl1`nl2X`nl3"
GitAt $ra @('commit','-qam','main: l0 + l2 -> l2X')
GitAt $ra @('push','-q','origin','main')
GitAt $ra @('checkout','-q','-b','topic',$SA)
Set-Content (Join-Path $ra 'f.ts') "l1`nl2X`nl3"
GitAt $ra @('commit','-qam','topic: l2 -> l2X')
GitAt $ra @('push','-q','origin','topic')
GitAt $ra @('checkout','-q','main')
$t0a = Bare-Tip $fa
Push-Location $ra
try { $o = AQ land -Branch topic -Onto main -Purpose 'no-op topic' } finally { Pop-Location }
Check 'A: refused a silent no-op (exit 11)' ($code -eq 11) "$code :: $o"
Check 'A: says REFUSED a silent no-op' ($o -match 'REFUSED a silent no-op') $o
Check 'A: main did NOT move' ((Bare-Tip $fa) -eq $t0a) $o
$topicStillThere = (& git --git-dir $fa.bare rev-parse --verify -q refs/heads/topic 2>$null)
Check 'A: the topic branch was NOT reaped' ([bool]$topicStillThere)
$ja = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { $_ | ConvertFrom-Json })
Check 'A: journaled land-noop-refused' (@($ja | Where-Object event -eq 'land-noop-refused').Count -ge 1)
Check 'A: never journaled a land success' (-not @($ja | Where-Object { $_.event -eq 'land' }).Count)

# ---- B: control - a real change MUST still land.
$fb = New-Fx 'fb'; $rb = $fb.repo
Set-Content (Join-Path $rb 'g.ts') 'v1'
GitAt $rb @('add','-A'); GitAt $rb @('commit','-qm','base')
$SB = "$(& git -C $rb rev-parse HEAD)".Trim()
GitAt $rb @('push','-q','-u','origin','main')
GitAt $rb @('checkout','-q','-b','topic',$SB)
Set-Content (Join-Path $rb 'g.ts') 'v2'; GitAt $rb @('commit','-qam','topic: v1 -> v2')
GitAt $rb @('push','-q','origin','topic')
GitAt $rb @('checkout','-q','main')
$t0b = Bare-Tip $fb
Push-Location $rb
try { $o = AQ land -Branch topic -Onto main -Purpose 'real change' } finally { Pop-Location }
Check 'B: a real change still lands (exit 0)' ($code -eq 0) "$code :: $o"
Check 'B: says landed' ($o -match 'landed topic') $o
Check 'B: main MOVED' ((Bare-Tip $fb) -ne $t0b) $o

# ---- C: unit - the fail-closed predicate, extracted from the engine (never dot-source the engine: it has
# top-level statements). The mutation swaps -eq for -ne and the truth table must FLIP (non-vacuous test).
$src = [IO.File]::ReadAllText($engine)
$mm = [regex]::Match($src, '(?ms)^function Test-LandNoop\([^\n]*\) \{.*?\n\}')
Check 'C: Test-LandNoop exists in the engine' $mm.Success
$fn = $mm.Value
Invoke-Expression $fn
Check 'C: (a,a) -> noop' ((Test-LandNoop 'a' 'a') -eq $true)
Check 'C: (a,b) -> not noop' ((Test-LandNoop 'a' 'b') -eq $false)
Check 'C: (empty,a) -> not noop' ((Test-LandNoop '' 'a') -eq $false)
Check 'C: (a,empty) -> not noop' ((Test-LandNoop 'a' '') -eq $false)
$mut = $fn -replace '-eq \$ontoSha', '-ne $ontoSha'
Check 'C: the mutation actually changed the text' ($mut -ne $fn)
Remove-Item function:Test-LandNoop -ErrorAction SilentlyContinue
Invoke-Expression $mut
Check 'C: MUTANT flips (a,a) -> not noop (mutation killed)' ((Test-LandNoop 'a' 'a') -eq $false)
Remove-Item function:Test-LandNoop -ErrorAction SilentlyContinue

foreach ($v in 'AGENTQ_HOME','CODAI_WT_ROOT','AGENTQ_CONFIG','AGENTQ_SESSION') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
if (Test-Path (Join-Path $tmp 'wt')) { Get-ChildItem -LiteralPath (Join-Path $tmp 'wt') -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object { $_.IsReadOnly = $false } }
cmd /c rmdir /s /q "`"$tmp`"" 2>$null
Check 'cleanup: the fixture root is gone' (-not (Test-Path -LiteralPath $tmp)) $tmp
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }