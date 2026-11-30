# The land pre-gate's RESERVED slot family (2026-11-30).
#
# WHY: the land pre-gate is MACHINERY with a bounded lifetime, and it used to lease `-Role scratch` - the
# pool every agent's scratch work competes for. Measured over 7 days: 191 of 349 `land-pregate-skipped`
# events (55%) were slot starvation (119x lease exit 7 "no scratch slot was free", 39x exit 3 "my session is
# at its slot share"). A SKIPPED pre-gate is the expensive outcome: the topic then runs its whole 5-40 min
# gate INSIDE the cap-1 land lock, which is where `land:codai`'s measured p90 = 1827 s / p99 = 11647 s /
# max = 23069 s come from. The fix gives the pre-gate its own family (`pregate-N`) and exempts it from the
# per-session fair share, because refusing machinery makes every OTHER agent wait longer.
#
# Part A exercises the exemption in the REAL function text (extracted, not re-implemented) so the assertion
# cannot drift from the code. Part B drives a real lease in an isolated fixture.
# Mutations: drop the exemption, drop the family, or drop the config read -> the suite must go red.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$bin = Split-Path -Parent $Aq
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqpg-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_AGENT_LIMIT = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
Remove-Item Env:\AGENTQ_NO_FAIRSHARE -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function Set-Cfg([string]$json) { [IO.File]::WriteAllText($cfg, $json) }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Reset-Journal { Remove-Item -LiteralPath (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Force -ErrorAction SilentlyContinue }
function Ev([string]$name) {
  $f = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
  if (-not (Test-Path $f)) { return @() }
  @(Get-Content $f | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ -and $_.event -eq $name })
}

# ------------------------------------------------------------------ part A: the exemption, in real text
Write-Host '=== A) the fair-share exemption, exercised in the REAL function text ==='
$core = [IO.File]::ReadAllText((Join-Path $bin 'agentq.ps1'))
$m = [regex]::Match($core, "(?ms)^function Test-SlotShareRefusal.*?^}")
Check 'A: Test-SlotShareRefusal is present' $m.Success
if (-not $m.Success) { Write-Host 'cannot continue'; exit 1 }
$fn = $m.Value
if ($env:AQPG_MUTATE -eq 'noexempt') {
  # The mutation: remove ONLY the early return, so the role falls through to the share computation below.
  $fn = $fn -replace "(?m)^\s*if \(\`$role -eq 'pregate'\) \{ return \`$null \}\r?\n", ''
  if ($fn -eq $m.Value) { Write-Host 'mutation noexempt did not apply' -ForegroundColor Red; exit 1 }
}
# Stubs: the exemption is the FIRST statement that reads $role, so only the pieces around it are needed.
$script:RefuseCalled = 0
$script:ReadOnly = $false
function Get-FairShare { [pscustomobject]@{ enabled = $true; slotsPerSession = 1 } }
function Get-TaskSlotBudget { [pscustomobject]@{ cap = 1; floor = 0; ceiling = 1; derived = 1; scratchHeld = 0; freeGB = 100; freeCommitGB = 100 } }
function Read-Leases { @([pscustomobject]@{ repo = 'r'; slot = 'task-1'; leaseId = 'x'; session = 'other'; stale = $false }) }
function Add-LeaseChats($l) { $l }
function Get-ShareChatId($l) { '' }
function Get-SlotShare($all, $sess, $cap, $chat, $repo) {
  # A refused verdict: 2 held >= share 1 while 2 units compete.
  [pscustomobject]@{ competing = $true; held = 2; share = 1; mode = 'session'; chat = ''; slotsPerSession = 1; sessions = 2; taskCap = 1 }
}
function Write-Journal([hashtable]$e) { $script:RefuseCalled++ }
# `P` is agentq's property-or-default helper and the refUSAL path needs it (the exemption path returns
# before it, which is why only the worker call needed this stub).
function P($o, $k, $d) { if ($o.PSObject.Properties[$k]) { return $o.$k } else { return $d } }
$Session = 's-test'
Invoke-Expression $fn
$rPre = Test-SlotShareRefusal 'r' 'pregate'
$rTask = Test-SlotShareRefusal 'r' 'task'
Write-Host ''
Check 'A: the pre-gate role is NOT refused' ($null -eq $rPre) "got: $rPre"
Check 'A: a worker role IS still refused (the share is not disabled)' ($null -ne $rTask) "got: $rTask"
Check 'A: the refusal still names the numbers for a worker' ("$rTask" -match 'share of') "$rTask"

# ------------------------------------------------------------------ part B: a real pregate lease
Write-Host ''
Write-Host '=== B) a real lease in the isolated fixture ==='
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare 2>$null
git init -q -b main $repo 2>$null
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add a.txt 2>$null
git -C $repo -c user.email=t@t -c user.name=t commit -qm init 2>$null
git -C $repo remote add origin $bare 2>$null
git -C $repo push -q -u origin main 2>$null

function Lease([string]$role, [string]$extra = '') {
  $a = @('lease', '-Role', $role, '-Purpose', "t $role", '-Json', '-MaxMin', '0')
  if ($extra) { $a += ($extra -split ' ') }
  $o = AQ @a
  $j = $null
  $line = @("$o" -split "`n" | Where-Object { $_ -match '^\{.*leaseId' } | Select-Object -Last 1)
  if ($line) { try { $j = "$line" | ConvertFrom-Json -AsHashtable } catch { $j = $null } }
  return @{ code = $script:code; json = $j; out = $o }
}

# A pre-gate slot is a REAL install target, so the fixture pins the resource knobs it depends on instead of
# inheriting them from whatever the machine is doing (the same reason test-agentq-slotshare.ps1 pins them).
Set-Cfg '{"taskSlotsPerRepo":2,"taskSlotsMachine":4,"scratchSlots":2,"scratchSlotsMax":2,"pregateSlots":2,"scratchMinFreeGB":0,"minFreeCommitGB":0,"minFreeGB":0,"fairShare":{"enabled":true,"slotsPerSession":1},"landPregateScratchWaitMin":0}'
Push-Location $repo
$l1 = Lease 'pregate'
Pop-Location
Write-Host ("  pregate lease -> code=$($l1.code) slot=$($l1.json.slot) role=$($l1.json.role)")
Check 'B: a pre-gate lease takes pregate-1' ($l1.code -eq 0 -and "$($l1.json.slot)" -eq 'pregate-1') "code=$($l1.code) slot=$($l1.json.slot)"
Check 'B: the recorded role is pregate' ("$($l1.json.role)" -eq 'pregate') "$($l1.json.role)"
Check 'B: the slot directory exists' (Test-Path -LiteralPath "$($l1.json.path)") "$($l1.json.path)"
Check 'B: it did NOT reuse a slot (reused is absent/false - D5 must not hand a pre-gate a shared tree)' (-not [bool]$l1.json.reused) "reused=$($l1.json.reused)"

# B2: the whole point - a pre-gate slot is NOT the scratch pool, and vice versa.
Push-Location $repo
$scr = Lease 'scratch'
Pop-Location
Write-Host ("  scratch lease -> code=$($scr.code) slot=$($scr.json.slot)")
Check 'B: a scratch lease never takes a pregate slot' ($scr.code -eq 0 -and "$($scr.json.slot)" -like 'scratch-*') "code=$($scr.code) slot=$($scr.json.slot)"
Check 'B: pregate-1 is still the pre-gate''s' (Test-Path -LiteralPath ("$env:CODAI_WT_ROOT\repo\pregate-1")) "$env:CODAI_WT_ROOT\repo\pregate-1"

# B3: the anti-reuse rule is in the code, and ONLY for this role - an assertion on the predicate itself,
# because a SECOND pre-gate lease would materialise pregate-2 (a real `git worktree add` + install in the
# fixture) and that is minutes of fixture time for a behaviour the predicate text pins exactly.
$v2t = [IO.File]::ReadAllText((Join-Path $bin 'agentq-v2.ps1'))
Check 'B: the D5 reuse path is skipped for the pre-gate role' ($v2t.Contains("if (-not `$Wait -and `$Role -ne 'pregate')")) 'the reuse predicate does not exclude pregate'
Check 'B: and is still taken for every other role (no regression for workers)' (($v2t.Contains('$script:ReuseRole')) -or $v2t.Contains('Get-SlotReuse')) 'the reuse machinery is gone'
# The ORDER matters and is pinned here: the pre-gate must try its own family FIRST (that is what removes the
# two measured refusals) and still fall back to scratch when the family is absent or busy, so a repo with
# `pregateSlots: 0` - and every machine before this change - keeps the previous behaviour exactly.
Check 'B: the pre-gate tries its own role before scratch' ($v2t.Contains("if ((Get-PregateSlotCount `$repo.Name) -gt 0) { `$roles += 'pregate' }") -and $v2t.Contains("`$roles += 'scratch'")) 'the role order is not pregate-then-scratch'
Check 'B: the rental is a loop over those roles (so a busy family falls back)' ($v2t.Contains('foreach ($rl in $roles)')) 'the fallback loop is gone'

Write-Host ''
Write-Host '=== C) the family SIZE, in the real Get-PregateSlotCount text ==='
# The count read is pure, so it is exercised directly across the three shapes the code documents: absent
# (default 1), a number (per repo), and a per-repo map. A wrong default is the failure that would silently
# give every repo a pool it did not ask for.
$cm = [regex]::Match($v2t, "(?ms)^function Get-PregateSlotCount.*?^}")
Check 'C: Get-PregateSlotCount is present' $cm.Success
if ($cm.Success) {
  $floorFn = $cm.Value
  if ($env:AQPG_MUTATE -eq 'nocount') { $floorFn = $floorFn -replace 'return 1', 'return 99' }
  function Get-Config { $script:testCfg }
  Invoke-Expression $floorFn
  $script:testCfg = @{}
  Check 'C: an absent key defaults to 1 (not 0, which would refuse every pre-gate)' ((Get-PregateSlotCount 'r') -eq 1) "got $(Get-PregateSlotCount 'r')"
  $script:testCfg = @{ pregateSlots = 4 }
  Check 'C: a numeric key is honoured for every repo' ((Get-PregateSlotCount 'r') -eq 4 -and (Get-PregateSlotCount 'other') -eq 4) "r=$(Get-PregateSlotCount 'r') other=$(Get-PregateSlotCount 'other')"
  $script:testCfg = @{ pregateSlots = @{ r = 3 } }
  Check 'C: a per-repo map is honoured, with 1 for a repo it does not name' ((Get-PregateSlotCount 'r') -eq 3 -and (Get-PregateSlotCount 'other') -eq 1) "r=$(Get-PregateSlotCount 'r') other=$(Get-PregateSlotCount 'other')"
  Check 'C: the candidate family is built from that count' ($v2t.Contains('elseif ($role -eq ''pregate'') { @(1..(Get-PregateSlotCount $repoName)')) 'the family does not read the count'
}

Write-Host ''
Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
