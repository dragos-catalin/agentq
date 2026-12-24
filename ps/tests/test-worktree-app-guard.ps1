# worktree.ps1 never touches a worktree the Copilot app manages (P0, 2026-12-24, ADR 0018).
# The hourly `copilot-worktree-prune` task runs `worktree.ps1 prune -All`, then `migrate -All -OlderThanHours 24`.
# At 19:58Z it deleted the LIVE app session worktree
# ...\CopilotCodingHome\<id>\copilot-worktrees\codai\test-user-special-chainsaw (WS10, active all day) together with
# its branch; earlier runs took test-user-vigilant-enigma (WS3) and six more. An app worktree is a registered
# worktree of the E:\gh clone; it stays clean and pushed (the session works through leased slots), its idle clock
# never moves, and no process names it on a command line (a shell's cwd is not in its command line) - so prune
# called it "clean, pushed, idle", deleted it, and the session lost its working directory mid-task.
# The rule: a worktree whose path lies under the app's home (`\CopilotCodingHome\`) or in a `\copilot-worktrees\`
# folder (any case) is APP-MANAGED. prune, migrate, relocate and remove never delete, move or migrate it - the app
# removes it when its session is archived. `copilot-meta.json` is NOT an app signal: `worktree.ps1 new` writes it
# into OUR slots' admin dirs (codai/task-1 carries one since 2026-10-06), so it must not exempt a slot.
#   A  prune keeps app worktrees (under copilot-worktrees, elsewhere under the app home, a copilot-worktrees folder in
#      another case) - even clean + pushed + idle - and their branches; the legacy worktree beside them is still
#      removed, and a standard slot carrying our own copilot-meta.json is still judged as a slot
#   B  migrate keeps them, while it still backs up and removes a legacy worktree
#   C  relocate never moves a dirty app worktree into the managed root
#   D  remove -Path refuses one, -Force or not
#   E  a dry run (-WhatIf) prunes no registration; a real prune does (git worktree prune still runs normally)
#   F  an app worktree whose directory is gone keeps its registration and its branch
#   G  worktree-prune-task.ps1: the destructive steps run only with `worktreePruneTask: true`; false, absent or an
#      unreadable config runs them as a -WhatIf dry run, and sweep, jobs prune and the store sync still run
param([string]$Bin = (Join-Path $PSScriptRoot '..\bin'))
$ErrorActionPreference = 'Stop'
$Bin = (Resolve-Path $Bin).Path
$Tool = Join-Path $Bin 'worktree.ps1'
# The fixture root must not itself lie on an app path, or every control would read as app-managed.
$appRx = '(?i)\\(copilot-worktrees|CopilotCodingHome)\\'
$root = @([IO.Path]::GetTempPath(), "$env:LOCALAPPDATA\Temp", "$env:SystemDrive\Temp") | Where-Object { $_ -and ("$_\" -notmatch $appRx) } | Select-Object -First 1
if (-not $root) { Write-Host 'FAIL no temp root outside the Copilot app paths for the fixture' -ForegroundColor Red; exit 1 }
$fx = Join-Path $root ('wtapp-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $fx | Out-Null
$env:CODAI_WT_ROOT = "$fx\.wt"; $env:AGENTQ_HOME = "$fx\coord"; $env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_SESSION = 'wtapp-test'; $env:AGENTQ_BIN = $Bin
'{"minFreeCommitGB":0,"taskSlotsPerRepo":3}' | Set-Content "$fx\cfg.json"; $env:AGENTQ_CONFIG = "$fx\cfg.json"
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }
function Run { $o = @(& pwsh -NoProfile @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function Registered { @(git -C $repo worktree list --porcelain | Where-Object { $_ -like 'worktree *' } | ForEach-Object { $_.Substring(9).Replace('/', '\').ToLowerInvariant() }) }
function IsRegistered([string]$p) { (Registered) -contains $p.ToLowerInvariant() }
function HasBranch([string]$b) { [bool]"$(git -C $repo rev-parse --verify -q "refs/heads/$b" 2>$null)".Trim() }
# The line worktree.ps1 printed for $p, if any (one line per worktree; the path is followed by its reason).
function LineFor([string]$out, [string]$p) { @($out -split "`n" | Where-Object { $_.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) -join ' | ' }
# A worktree the way the Copilot app makes one: a new branch off origin/main, pushed, nothing dirty.
function New-Wt([string]$path, [string]$branch) {
  New-Item -ItemType Directory -Force (Split-Path -Parent $path) | Out-Null
  git -C $repo worktree add -q -b $branch $path origin/main 2>$null
  git -C $repo push -q origin $branch 2>$null
}
try {
  $bare = "$fx\remote.git"; $repo = "$fx\gh\repo"
  New-Item -ItemType Directory -Force $bare, $repo | Out-Null
  git -C $bare init -q --bare -b main
  git -C $repo init -q -b main; git -C $repo config user.email t@t; git -C $repo config user.name t
  'x' | Set-Content "$repo\a.txt"; git -C $repo add a.txt; git -C $repo commit -q -m init
  git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
  $apps = "$fx\CopilotCodingHome\abc123\copilot-worktrees\repo"
  $appA = "$apps\test-user-alpha"                                 # the incident's shape
  $appB = "$fx\CopilotCodingHome\abc123\other\test-user-beta"     # elsewhere under the app's home
  $appC = "$fx\elsewhere\Copilot-Worktrees\repo\test-user-gamma"  # a copilot-worktrees folder outside it, another case
  $legacy = "$fx\legacy\repo-old-wt"                              # control: an ordinary clean, pushed, idle worktree
  $slot = "$fx\.wt\repo\task-3"                                   # control: a standard slot with OUR copilot-meta.json
  New-Wt $appA 'test-user-alpha'; New-Wt $appB 'test-user-beta'; New-Wt $appC 'test-user-gamma'; New-Wt $legacy 'old-wt'; New-Wt $slot 'slot-3'
  $slotAdmin = "$(git -C $slot rev-parse --path-format=absolute --git-dir)".Trim().Replace('/', '\')
  @{ created = (Get-Date).ToString('o'); purpose = 'slot via new'; ref = 'HEAD'; creator = 'worktree.ps1' } | ConvertTo-Json | Set-Content (Join-Path $slotAdmin 'copilot-meta.json')
  Check 'fixture: five clean, pushed worktrees are registered' (@($appA, $appB, $appC, $legacy, $slot | Where-Object { IsRegistered $_ }).Count -eq 5) ((Registered) -join ', ')

  # ---- A: prune (-OlderThanHours 0: everything counts as idle)
  $o = Run -File $Tool prune -Repo $repo -OlderThanHours 0
  Check 'A1 prune keeps the app worktree under copilot-worktrees (the incident shape)' ((Test-Path "$appA\a.txt") -and (IsRegistered $appA) -and (LineFor $o $appA) -match 'app-managed') $o
  Check 'A2 prune keeps a worktree elsewhere under the app home' ((Test-Path "$appB\a.txt") -and (LineFor $o $appB) -match 'app-managed') (LineFor $o $appB)
  Check 'A3 prune keeps a worktree in a copilot-worktrees folder of another case' ((Test-Path "$appC\a.txt") -and (LineFor $o $appC) -match 'app-managed') (LineFor $o $appC)
  Check 'A4 their branches are kept' ((HasBranch 'test-user-alpha') -and (HasBranch 'test-user-beta') -and (HasBranch 'test-user-gamma')) ''
  Check 'A5 control: the clean, pushed, idle legacy worktree is still removed' ((-not (Test-Path $legacy)) -and -not (IsRegistered $legacy)) $o
  Check 'A6 control: our own copilot-meta.json does not make a slot app-managed (judged as a standard slot)' ((Test-Path "$slot\a.txt") -and (LineFor $o $slot) -match 'standard task slot' -and (LineFor $o $slot) -notmatch 'app-managed') (LineFor $o $slot)

  # ---- B: migrate keeps app worktrees and still backs up + removes a legacy one
  $legacy2 = "$fx\legacy\repo-mig-wt"
  New-Wt $legacy2 'mig-wt'
  'u' | Set-Content "$legacy2\u.txt"
  $o = Run -File $Tool migrate -Repo $repo -OlderThanHours 0
  Check 'B1 migrate keeps every app worktree' ((Test-Path "$appA\a.txt") -and (Test-Path "$appB\a.txt") -and (Test-Path "$appC\a.txt") -and (LineFor $o $appA) -match 'app-managed') $o
  Check 'B2 control: migrate still backs up and removes a legacy worktree' ((-not (Test-Path $legacy2)) -and $o -match 'refs/backup/wt/repo/legacy-repo-mig-wt/') $o

  # ---- C: relocate never moves a dirty app worktree into the managed root (each section has its own fixture)
  $appR = "$apps\test-user-reloc"
  New-Wt $appR 'test-user-reloc'
  'dirty' | Add-Content "$appR\a.txt"
  $o = Run -File $Tool relocate -Repo $repo -OlderThanHours 0
  Check 'C1 relocate leaves a dirty app worktree where it is' ((Test-Path "$appR\a.txt") -and ("$(Get-Content "$appR\a.txt" -Raw -ErrorAction SilentlyContinue)" -match 'dirty') -and @(Get-ChildItem "$fx\.wt\repo" -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'reloc' }).Count -eq 0) $o

  # ---- D: remove -Path refuses an app worktree, -Force or not (it is fresh, so -Force would override 'active')
  $appX = "$apps\test-user-rm"
  New-Wt $appX 'test-user-rm'
  $o = Run -File $Tool remove -Repo $repo -Path $appX -Force
  Check 'D1 remove -Force refuses an app worktree (non-zero, says app-managed)' ($code -ne 0 -and (Test-Path "$appX\a.txt") -and $o -match 'app-managed') "exit=$code :: $o"

  # ---- E: a dry run prunes no registration; a real prune does (no app worktree is missing yet)
  $stale = "$fx\legacy\repo-stale-wt"
  New-Wt $stale 'stale-wt'
  cmd /c rmdir /s /q "`"$stale`"" 2>$null
  Check 'E0 fixture: a legacy worktree directory is gone, its registration is not' ((-not (Test-Path $stale)) -and (IsRegistered $stale)) ''
  $o = Run -File $Tool prune -Repo $repo -OlderThanHours 0 -WhatIf
  Check 'E1 prune -WhatIf leaves the stale registration (a dry run changes nothing)' (IsRegistered $stale) $o
  $o = Run -File $Tool prune -Repo $repo -OlderThanHours 0
  Check 'E2 a real prune drops the stale legacy registration (git worktree prune still runs)' (-not (IsRegistered $stale)) $o

  # ---- F: an app worktree whose directory is gone keeps its registration for its session / the app to repair
  $appD = "$apps\test-user-delta"
  New-Wt $appD 'test-user-delta'
  cmd /c rmdir /s /q "`"$appD`"" 2>$null
  $o = Run -File $Tool prune -Repo $repo -OlderThanHours 0
  Check 'F1 prune keeps the registration of an app worktree whose directory is gone' (IsRegistered $appD) $o
  Check 'F2 ... keeps its branch, and says why' ((HasBranch 'test-user-delta') -and (LineFor $o $appD) -match 'app-managed') (LineFor $o $appD)

  # ---- G: the scheduled task runs the destructive steps only with worktreePruneTask: true
  $tb = "$fx\taskbin"; New-Item -ItemType Directory -Force $tb | Out-Null
  Copy-Item -LiteralPath (Join-Path $Bin 'worktree-prune-task.ps1') -Destination $tb
  $mark = "$fx\task-calls.txt"
  $stub = 'Add-Content -LiteralPath $env:WTAPP_MARK -Value ("{0} " + ($args -join " "))'
  foreach ($n in 'agentq', 'worktree', 'jobs') { Set-Content -LiteralPath (Join-Path $tb "$n.ps1") -Value ($stub -f $n) }
  Set-Content -LiteralPath (Join-Path $tb 'agentq-store.mjs') -Value "import { appendFileSync } from 'node:fs'; appendFileSync(process.env.WTAPP_MARK, 'store ' + process.argv.slice(2).join(' ') + '\r\n');"
  function Invoke-Task($cfgText) {
    Remove-Item -LiteralPath $mark -ErrorAction SilentlyContinue
    $c = Join-Path $tb 'agentq-config.json'
    [IO.File]::WriteAllText($c, $cfgText)
    $saved = @{ cfg = $env:AGENTQ_CONFIG; prof = $env:USERPROFILE }
    Remove-Item Env:AGENTQ_CONFIG -ErrorAction SilentlyContinue   # the task reads the config next to it
    # The log goes to the fixture: WORKTREE_PRUNE_LOG, and USERPROFILE for a task script that predates that knob.
    New-Item -ItemType Directory -Force "$fx\home\.codai" | Out-Null
    $env:WTAPP_MARK = $mark; $env:WORKTREE_PRUNE_LOG = "$fx\task.log"; $env:USERPROFILE = "$fx\home"
    try { $null = & pwsh -NoProfile -File (Join-Path $tb 'worktree-prune-task.ps1') 2>&1 } finally { $env:AGENTQ_CONFIG = $saved.cfg; $env:USERPROFILE = $saved.prof; Remove-Item Env:WORKTREE_PRUNE_LOG -ErrorAction SilentlyContinue }
    @(Get-Content -LiteralPath $mark -ErrorAction SilentlyContinue)
  }
  function Destructive($calls) { @($calls | Where-Object { ($_ -match '^worktree (prune|migrate)\b') -and ($_ -notmatch '-WhatIf') }) }
  function Housekeeping($calls) { (@($calls | Where-Object { $_ -match '^agentq sweep' }).Count -eq 1) -and (@($calls | Where-Object { $_ -match '^jobs prune' }).Count -eq 1) -and (@($calls | Where-Object { $_ -match '^store sync' }).Count -eq 1) }
  $cOff = Invoke-Task '{"worktreePruneTask": false}'
  Check 'G1 worktreePruneTask false: no destructive step; prune runs as a -WhatIf dry run' (@(Destructive $cOff).Count -eq 0 -and @($cOff | Where-Object { $_ -match '^worktree prune -All -WhatIf' }).Count -eq 1) ($cOff -join ' | ')
  Check 'G2 ... and sweep, jobs prune and the store sync still run' (Housekeeping $cOff) ($cOff -join ' | ')
  $logOff = "$(Get-Content "$fx\task.log" -Raw -ErrorAction SilentlyContinue)"
  $cBad = Invoke-Task '{ this is not json'
  Check 'G3 an unreadable config fails closed: no destructive step, housekeeping runs' (@(Destructive $cBad).Count -eq 0 -and (Housekeeping $cBad)) ($cBad -join ' | ')
  $cAbsent = Invoke-Task '{"taskSlotsPerRepo": 3}'
  Check 'G4 an absent key is off as well' (@(Destructive $cAbsent).Count -eq 0 -and (Housekeeping $cAbsent)) ($cAbsent -join ' | ')
  $cOn = Invoke-Task '{"worktreePruneTask": true}'
  Check 'G5 worktreePruneTask true: prune -All and migrate -All run' (@($cOn | Where-Object { $_ -match '^worktree prune -All$' }).Count -eq 1 -and @($cOn | Where-Object { $_ -match '^worktree migrate -All -OlderThanHours 24' }).Count -eq 1 -and (Housekeeping $cOn)) ($cOn -join ' | ')
  Check 'G6 the log says why a run was a dry run' ($logOff -match 'DRY RUN') $logOff
} finally {
  foreach ($w in @(Registered | Where-Object { $_ -ne $repo.ToLowerInvariant() })) { git -C $repo worktree remove --force $w 2>$null }
  Remove-Item Env:WTAPP_MARK, Env:WORKTREE_PRUNE_LOG, Env:AGENTQ_BIN -ErrorAction SilentlyContinue
  cmd /c rmdir /s /q "`"$fx`"" 2>$null
}
if ($fails) { Write-Host "$fails FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL PASS'
exit 0
