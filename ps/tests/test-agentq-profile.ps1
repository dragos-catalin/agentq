# `agentq-profile -Check` is the regression gate on top of the fleet baselines. It can only be trusted
# if it goes RED when the shape really regresses and GREEN when it does not, so both directions are
# pinned here on synthetic baseline pairs - the verdict is driven from the PRODUCTION function
# (extracted from bin\agentq-profile.ps1 by AST, so a rename or a reference to the caller's script
# scope fails this suite instead of silently passing).
#
# The property that matters and is easy to get wrong: `depth` must NOT be part of the verdict. Depth is
# the queue at the instant the profiler ran; a gate run queues its own land, so a depth-based verdict
# would be red every time the gate ran - a gate that fails for the reason it caused. Only sharing (a
# config fact) and historical p90 are allowed to decide.
param([string]$Source = (Join-Path (Split-Path $PSScriptRoot) 'bin\agentq-profile.ps1'))
$ErrorActionPreference = 'Stop'
$fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { Write-Host "PASS $Name" } else { Write-Host "FAIL $Name - $Detail"; $script:fail++ }
}

# ---- the pure verdict, straight out of the production file -----------------------------------------
$tok = $null; $errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$tok, [ref]$errs)
Check 'the profiler parses' (@($errs).Count -eq 0) "$(@($errs).Count) parse error(s)"
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Compare-ProfileBaseline' }, $true))
Check 'Compare-ProfileBaseline is defined in agentq-profile.ps1' ($fns.Count -eq 1) "found $($fns.Count) in $Source"
if ($fns.Count -ne 1) { Write-Host "$([math]::Max($fail, 1)) FAILED"; exit 1 }
. ([scriptblock]::Create($fns[0].Extent.Text))
if (-not (Get-Command Compare-ProfileBaseline -ErrorAction SilentlyContinue)) {
  Write-Host "$([math]::Max($fail, 1)) FAILED (Compare-ProfileBaseline is not in $Source - nothing to drive)"
  exit 1
}

function Base([hashtable]$Share, [array]$Repos) {
  [pscustomobject]@{
    sharing = @($Share.GetEnumerator() | ForEach-Object { [pscustomobject]@{ workspace = $_.Key; repos = @($_.Value); n = @($_.Value).Count } })
    repos   = @($Repos)
  }
}
function Rep([string]$Repo, [string]$Ws, [double]$P90, [int]$ShareN = 1, [int]$Depth = 0) {
  [pscustomobject]@{ repo = $Repo; workspace = $Ws; shareN = $ShareN; landDepth = $Depth; holderMin = 0; p50Min = 0; p90Min = $P90; slots = 0; stale = 0; gateSec = $null }
}

# ---- no change = no finding (the green direction) ---------------------------------------------------
$same = Base @{ 'codai' = @('codai', 'dashy') } @((Rep 'codai' 'codai' 0 2), (Rep 'dashy' 'codai' 0 2))
Check 'an unchanged baseline reports nothing' (@(Compare-ProfileBaseline $same $same 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $same $same 5) -join ' | ')"

# ---- sharing grew = a finding (a repo was added to a workspace that already served others) ----------
$grew = Base @{ 'codai' = @('codai', 'dashy', 'freimi') } @((Rep 'codai' 'codai' 0 3), (Rep 'dashy' 'codai' 0 3), (Rep 'freimi' 'codai' 0 3))
$f = @(Compare-ProfileBaseline $same $grew 5)
Check 'sharing growing is a finding' ($f.Count -ge 1) "got $(@($f).Count)"
Check 'the sharing finding names the workspace and the counts' (($f -join ' ') -match "codai' 2 -> 3") "got $($f -join ' | ')"

# ---- a SPLIT is an improvement, never a regression --------------------------------------------------
$split = Base @{ 'codai' = @('codai', 'dashy') } @((Rep 'codai' 'codai' 0 1), (Rep 'dashy' 'dashy' 0 1))
Check 'sharing FALLING is not a finding (the whole point of the split)' (@(Compare-ProfileBaseline $same $split 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $same $split 5) -join ' | ')"

# ---- p90 at/over the floor = a finding, below it = not ----------------------------------------------
$slow = Base @{ 'brivio' = @('brivio') } @((Rep 'brivio' 'brivio' 13.8 1))
Check 'p90 over the floor is a finding' (@(Compare-ProfileBaseline $same $slow 5).Count -ge 1) 'expected a finding'
Check 'the p90 finding names the repo and the value' ((@(Compare-ProfileBaseline $same $slow 5) -join ' ') -match 'p90 13.8 m >= 5 m on land:brivio') "got $(@(Compare-ProfileBaseline $same $slow 5) -join ' | ')"
$border = Base @{ 'x' = @('x') } @((Rep 'x' 'x' 5 1))
$justUnder = Base @{ 'x' = @('x') } @((Rep 'x' 'x' 4.9 1))
# These three are about the FLOOR, so both sides must describe the SAME workspaces - comparing against
# $same (a different set of workspaces) would add a sharing finding and make the assertion prove nothing.
$prevX = Base @{ 'x' = @('x') } @((Rep 'x' 'x' 0 1))
$prevB = Base @{ 'brivio' = @('brivio') } @((Rep 'brivio' 'brivio' 0 1))
Check 'p90 exactly at the floor is a finding (>=, not >)' (@(Compare-ProfileBaseline $prevX $border 5).Count -ge 1) "got $(@(Compare-ProfileBaseline $prevX $border 5) -join ' | ')"
Check 'p90 just under the floor is not a finding' (@(Compare-ProfileBaseline $prevX $justUnder 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $prevX $justUnder 5) -join ' | ')"
Check 'the floor is honoured when raised' (@(Compare-ProfileBaseline $prevB $slow 20).Count -eq 0) 'a higher floor must clear a 13.8 m p90'

# ---- THE PROPERTY THAT PROTECTS THE GATE: depth alone is never a finding ----------------------------
# A gate run queues its own land; if depth decided the verdict the gate would be red every time.
$deep = Base @{ 'codai' = @('codai') } @((Rep 'codai' 'codai' 0 1 9))
Check 'a deep queue with a fast historical p90 is NOT a regression (the gate must not fail on its own land)' (@(Compare-ProfileBaseline $same $deep 5).Count -eq 0) "got $(@(Compare-ProfileBaseline $same $deep 5) -join ' | ')"

# ---- an unknown workspace in the new baseline is a new share, not a crash ---------------------------
$newWs = Base @{ 'brand-new' = @('brand-new') } @((Rep 'brand-new' 'brand-new' 0 1))
Check 'a workspace absent from the previous baseline counts as 0 -> 1' (@(Compare-ProfileBaseline $same $newWs 5).Count -ge 1) 'expected a finding'

# ---- wiring: the script really has the -Check switch and really calls the verdict -------------------
$txt = [IO.File]::ReadAllText($Source)
Check 'the script declares a -Check switch' ($txt -match '(?m)^\s*\[switch\]\$Check\b') 'no [switch]$Check in the param block'
Check 'the script compares two baselines through Compare-ProfileBaseline' ($txt -match '(?m)^\s*\$findings = @\(Compare-ProfileBaseline ') 'the -Check block does not call the shared verdict'
Check 'the script exits 1 on a regression' ($txt -match '(?s)-Check.*?exit 1') 'no exit 1 path in the -Check block'
Check 'the script sets a nonzero exit for the gate' ($txt -match '\$CheckP90Min') 'the floor override is not wired'

if ($fail) { Write-Host "$fail FAILED"; exit 1 }
Write-Host 'ALL PASS'
exit 0
