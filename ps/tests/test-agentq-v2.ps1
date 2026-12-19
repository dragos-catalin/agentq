# Behavioural tests for agentq v2 (ADR 0001): slot leases, stale expiry + backup, break-by-id,
# release phases + supersede + coalescing, landing queue (dedupe, CHANGELOG union, conflict).
# Isolated: AGENTQ_HOME, CODAI_WT_ROOT and AGENTQ_CONFIG point into %TEMP%; a bare repo = origin.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqv2-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
# NO_FETCH (2026-12-02): the lease path runs `git fetch origin` once per lease (~0.7-1.8 s, measured
# 2026-11-27) and this suite pins lease BOOKKEEPING (status / relayout / reap), never the fetch itself - the
# same opt-out `test-slot-budget.ps1` already sets. Production keeps the fetch. `agentq v2` is one of the
# four heaviest suites of the gate (153 s pooled), and the spawn is pure contention on a loaded machine.
$env:AGENTQ_NO_FETCH = '1'
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_SESSION = 'test-A'
$cfg = Join-Path $tmp 'cfg.json'
New-Item -ItemType Directory -Force $tmp | Out-Null
# leaseIdleMin 1: ADR 0012 makes a lease with a DEAD owner stale at leaseIdleMin (it no longer reads
# leaseDeadIdleMin), so the "dead owner + idle > 1 min -> STALE" check below needs this knob set; without
# it the dead-owner threshold is the default 45 and idle 3 would not be stale.
#
# MARGE DE TIMP (2026-11-25): leaseDirtyIdleMin era 2 min, iar testul de mai jos scrie heartbeat-ul la
# -90 s, deci avea 30 s de marjă ca să ajungă de la `status` la `sweep`. Fiecare `AQ` pornește un pwsh
# nou: sub încărcare (3 instalatoare concurente × run-all -Parallel 4) un check ajunge la ~16 s
# (log real: `agentq v2 exit=1 pass=22 fail=1 sec=379`), deci marja se epuiza și sweep expira corect
# slotul → suita roșie → install.ps1 refuza instalarea. 10 min de marjă în loc de 2.
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"pinned":{"repo":["db-live"]},"leaseIdleMin":1,"leaseDeadIdleMin":1,"leaseDirtyIdleMin":10,"leaseMaxIdleMin":5,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
# AQ joins its lines into ONE string, and `2>&1` merges the engine's stderr INTO it, so a human note that the
# engine writes to stderr (a takeover note, or init's "has uncommitted work and its HEAD must move" warning)
# sits beside the JSON. `$o | Select-Object -Last 1` on a STRING is a no-op that returns the whole text, so
# ConvertFrom-Json then died on the note's first letter (`Unexpected character ... : a`). MEASURED 2026-12-16
# (aq28 gate + a serial re-run): that is how `agentq v2` went exit=1/fail=0 - an uncaught exception, not a
# queue defect. Json() tries the whole text first (so a pure-JSON output is unchanged) and otherwise extracts
# the document between the first opening and the last closing bracket.
function Json([string]$text) {
  try { return ($text | ConvertFrom-Json) } catch { }
  $k = -1
  foreach ($ch in [char]'{', [char]'[') { $i = $text.IndexOf($ch); if ($i -ge 0 -and ($k -lt 0 -or $i -lt $k)) { $k = $i } }
  $e = [Math]::Max($text.LastIndexOf('}'), $text.LastIndexOf(']'))
  if ($k -lt 0 -or $e -le $k) { throw "no JSON document in the output: $text" }
  $text.Substring($k, $e - $k + 1) | ConvertFrom-Json
}

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b dev $bare
git init -q -b dev $repo; git -C $repo config user.email t@t; git -C $repo config user.name t
Set-Content (Join-Path $repo 'a.txt') 'a'; Set-Content (Join-Path $repo 'CHANGELOG.md') "# Changelog`n"
git -C $repo add a.txt CHANGELOG.md; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin dev 2>$null
Push-Location $repo
try {
  # --- leases ---------------------------------------------------------------------------
  $o = AQ lease -Purpose 'feature x' -Branch feat/x -Json
  $l1 = Json $o
  Check 'lease task -> task-1 under wt root' ($code -eq 0 -and $l1.slot -eq 'task-1' -and (Test-Path (Join-Path $l1.path 'a.txt'))) $o
  Check 'lease checks out the branch' ((git -C $l1.path rev-parse --abbrev-ref HEAD) -eq 'feat/x')
  # ADR 0012 refuses a second task lease in one session unless the slot is named -> name it (the
  # deliberate override); a plain second lease would exit 3 and break the JSON parse below.
  $o = AQ lease -Slot task-2 -Purpose 'feature y' -Json; $l2 = Json $o
  Check 'second lease -> task-2' ($l2.slot -eq 'task-2') $o
  $o = AQ lease -Purpose 'too many' -NoWait
  Check 'per-repo task cap refuses (exit 3)' ($code -eq 3) $o
  $o = AQ lease -Slot 'v3-dmarc' -Purpose 'ad hoc'
  Check 'non-standard slot name refused' ($code -ne 0 -and $o -match 'not a standard slot') $o
  $o = AQ lease -Slot 'db-live' -Purpose 'pinned' -Json; $lp = Json $o
  Check 'pinned slot from config works' ($lp.role -eq 'pinned') $o
  # machine cap = 3 tasks: a second repo's task lease is refused while 2 are held here? cap counts tasks only (2 held) -> allowed once
  $o = AQ lease-check -Path (Join-Path $l1.path 'sub\dir')
  Check 'lease-check inside slot -> LEASED exit 3' ($code -eq 3 -and $o -match 'LEASED repo/task-1') $o
  $o = AQ lease-check -Path $env:CODAI_WT_ROOT
  Check 'lease-check on parent dir -> LEASED' ($code -eq 3) $o
  $o = AQ lease-check -Path (Join-Path $env:CODAI_WT_ROOT 'repo\task-3')
  Check 'lease-check unrelated path -> FREE' ($code -eq 0) $o
  $st = Json (AQ status -Json)
  Check 'status -Json lists leases' (@($st.leases).Count -eq 3) "$(@($st.leases).Count)"

  # break-by-id: foreign session without id / without reason refused
  $env:AGENTQ_SESSION = 'test-B'
  $o = AQ unlease -Repo $l1.path
  Check 'unlease without -LeaseId refused (exit 2)' ($code -eq 2) $o
  $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId
  Check 'foreign unlease without -Reason refused' ($code -eq 2) $o
  $env:AGENTQ_SESSION = 'test-A'

  # unlease with dirty + untracked + unpushed state -> backup ref on origin, proven
  Set-Content (Join-Path $l1.path 'a.txt') 'edited'; Set-Content (Join-Path $l1.path 'new.txt') 'untracked'
  git -C $l1.path -c user.email=t@t -c user.name=t commit -qm 'local only' --allow-empty
  $o = AQ unlease -Repo $l1.path -LeaseId $l1.leaseId
  $ref = ([regex]::Match($o, 'refs/backup/wt/[^\s)]+')).Value
  Check 'unlease backs up to refs/backup/wt/... ' ($code -eq 0 -and $ref) $o
  $remoteSha = ((git -C $repo ls-remote origin $ref) -split '\s+')[0]
  Check 'backup ref exists on origin' ([bool]$remoteSha)
  Check 'backup contains tracked edit' ((git -C $repo --git-dir=$bare show "${remoteSha}:a.txt") -eq 'edited')
  Check 'backup contains untracked file' ((git -C $repo --git-dir=$bare show "${remoteSha}:new.txt") -eq 'untracked')
  Check 'backup parent = unpushed local commit' ((git --git-dir=$bare log -1 --format=%s "$remoteSha^") -eq 'local only')
  Check 'no stash used' (-not (git -C $repo stash list))
  Check 'branches untouched (feat/x still exists)' ([bool](git -C $repo rev-parse --verify -q refs/heads/feat/x))
  Check 'unlease detaches the slot (branch no longer checked out)' ((git -C $l1.path rev-parse --abbrev-ref HEAD) -eq 'HEAD')

  # reuse: next lease of task-1 is reset clean at the ref
  $o = AQ lease -Slot task-1 -Purpose 'reuse' -Json
  if ($env:AGENTQ_SUITE_DEBUG) { Write-Host ("DBG| code=" + $script:code + " firstLine=" + (($o -split "`n")[0])) }
  $l3 = Json $o
  Check 'reused slot is clean at origin/dev' ((Test-Path (Join-Path $l3.path 'new.txt')) -eq $false -and (Get-Content (Join-Path $l3.path 'a.txt')) -eq 'a') $o

  # stale: dead owner + idle > 1 min -> sweep backs up and expires
  $lf = Join-Path $env:AGENTQ_HOME 'leases\repo\task-2.json'
  $j = Get-Content $lf -Raw | ConvertFrom-Json; $j.pid = 999999; $j | ConvertTo-Json | Set-Content $lf
  Set-Content (Join-Path $l2.path 'wip.txt') 'wip'
  # 2026-11-22: a slot holding unsaved work is NOT expired at leaseIdleMin (agents lost work to expiries
  # whose owner pid was a throw-away tool-call shell); it is kept until leaseDirtyIdleMin.
  [IO.File]::SetLastWriteTimeUtc("$lf.hb", [DateTime]::UtcNow.AddSeconds(-90))
  $st = Json (AQ status -Json)
  Check 'dead owner + dirty slot + idle < dirtyIdle -> kept' ((@($st.leases) | Where-Object slot -eq 'task-2').stale -eq $false)
  $o = AQ sweep
  Check 'sweep keeps a lease with unsaved work' ((Test-Path $lf) -and $o -notmatch 'expired repo/task-2') $o
  # > dirtyIdle (10 min) cu marjă mare, ca și sub încărcare să fie STALE când ajunge la assert
  [IO.File]::SetLastWriteTimeUtc("$lf.hb", [DateTime]::UtcNow.AddMinutes(-16))
  $st = Json (AQ status -Json)
  Check 'dead owner + idle > dirtyIdle -> STALE' ((@($st.leases) | Where-Object slot -eq 'task-2').stale -eq $true)
  $o = AQ sweep
  Check 'sweep expires stale lease' ($o -match 'expired repo/task-2' -and -not (Test-Path $lf)) $o
  $j = @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.event -eq 'lease-expire' })
  Check 'expire journaled with backup ref' ($j.Count -eq 1 -and $j[0].ref -like 'refs/backup/wt/repo/task-2/*')
  # alive owner but idle > max -> stale too; alive + recently active -> not stale
  $lf3 = Join-Path $env:AGENTQ_HOME 'leases\repo\task-1.json'
  $st = Json (AQ status -Json)
  Check 'alive recent lease not stale' ((@($st.leases) | Where-Object slot -eq 'task-1').stale -eq $false)
  # renew via agentq call from inside the slot
  [IO.File]::SetLastWriteTimeUtc("$lf3.hb", [DateTime]::UtcNow.AddMinutes(-4))
  Push-Location $l3.path; AQ note -Message 'activity' | Out-Null; Pop-Location
  $age = ([DateTime]::UtcNow - (Get-Item "$lf3.hb").LastWriteTimeUtc).TotalSeconds
  Check 'agentq call inside slot renews lease' ($age -lt 30) "age ${age}s"
  [IO.File]::SetLastWriteTimeUtc("$lf3.hb", [DateTime]::UtcNow.AddMinutes(-6))
  $st = Json (AQ status -Json)
  Check 'alive owner but idle > maxIdle -> STALE' ((@($st.leases) | Where-Object slot -eq 'task-1').stale -eq $true)
  AQ renew -Path $l3.path | Out-Null
  # failed backup keeps the lease (fail closed): break origin, make dirty, expire
  git -C $repo remote set-url origin (Join-Path $tmp 'missing.git')
  Set-Content (Join-Path $l3.path 'x.txt') 'x'
  [IO.File]::SetLastWriteTimeUtc("$lf3.hb", [DateTime]::UtcNow.AddMinutes(-6))
  $o = AQ sweep
  Check 'backup failure keeps the lease' ((Test-Path $lf3) -and $o -match 'KEPT') $o
  git -C $repo remote set-url origin $bare
  AQ unlease -Repo $l3.path -LeaseId $l3.leaseId | Out-Null
  AQ unlease -Repo $lp.path -LeaseId $lp.leaseId | Out-Null
  # A branch git refuses names git's own reason. `feat/x` exists, so `feat/x/sub` is a ref D/F conflict;
  # the old fixed "(checked out in another worktree?)" sent an agent hunting for a worktree (2026-12-19).
  $o = AQ lease -Purpose 'df conflict' -Branch feat/x/sub -Json
  Check 'lease: a branch git refuses names git''s reason, not a guess' ($code -ne 0 -and $o -match 'feat/x' -and $o -match 'exists|cannot lock ref' -and $o -notmatch 'another worktree') $o
  Check 'lease: the refused lease is released' (@((Json (AQ status -Json)).leases | Where-Object { $_ }).Count -eq 0)

  # --- release runs -----------------------------------------------------------------------
  $sha1 = (git -C $repo rev-parse HEAD).Trim()
  $rf = AQ release-begin -Target web -Sha $sha1 -Follow dev -OwnerPid $PID -Purpose 'r1'
  $env:AGENTQ_RELEASE_FILE = ($rf -split "`n" | Select-Object -Last 1).Trim()
  Check 'release-begin writes record' (Test-Path $env:AGENTQ_RELEASE_FILE) $rf
  $o = AQ release-begin -Target web -Sha $sha1 -OwnerPid $PID
  Check 'second release-begin same target refused' ($code -eq 3) $o
  AQ release-phase -Phase preflight | Out-Null
  Check 'safe phase -> exit 0' ($code -eq 0)
  # landing during safe phase -> preempt; next checkpoint exits 4
  Set-Content (Join-Path $repo 'b.txt') 'b'; git -C $repo add b.txt; git -C $repo commit -qm b
  $o = AQ commit -Purpose 'land b' -Message 'feat: b' -Paths 'c.txt' 2>&1
  git -C $repo push -q origin dev 2>$null
  $sha2 = (git -C $repo rev-parse HEAD).Trim()
  $o = AQ notify-landing -Branch dev -Sha $sha2
  Check 'landing during safe phase -> preempt' ($o -match 'web:preempt') $o
  AQ release-phase -Phase build | Out-Null
  Check 'checkpoint after preempt -> exit 4 SUPERSEDED' ($code -eq 4)
  $e = Json (AQ release-end -State failed)
  Check 'release-end after supersede -> next = new tip' ($e.state -eq 'superseded' -and $e.next -eq $sha2) ($e | ConvertTo-Json -Compress)
  # new run on sha2; unsafe phase -> landings coalesce into ONE pending
  $rf = AQ release-begin -Target web -Sha $sha2 -Follow dev -OwnerPid $PID
  $env:AGENTQ_RELEASE_FILE = ($rf -split "`n" | Select-Object -Last 1).Trim()
  AQ release-phase -Phase staging -Unsafe | Out-Null
  $o = AQ notify-landing -Branch dev -Sha 'aaaaaaaaaaaa'
  $o2 = AQ notify-landing -Branch dev -Sha 'bbbbbbbbbbbb'
  Check 'landing during unsafe phase -> pending' ($o -match 'web:pending' -and $o2 -match 'web:pending') "$o / $o2"
  AQ release-phase -Phase prod -Unsafe | Out-Null
  Check 'committed run is NOT preempted (exit 0)' ($code -eq 0)
  $o = AQ release-cancel -Target web -Reason 'test'
  Check 'release-cancel refused after unsafe phase' ($code -eq 3) $o
  $e = Json (AQ release-end -State done)
  Check 'done run -> next = NEWEST pending only' ($e.next -eq 'bbbbbbbbbbbb') ($e | ConvertTo-Json -Compress)
  # failed committed run: no next
  $rf = AQ release-begin -Target web -Sha $sha2 -Follow dev -OwnerPid $PID
  $env:AGENTQ_RELEASE_FILE = ($rf -split "`n" | Select-Object -Last 1).Trim()
  AQ release-phase -Phase prod -Unsafe | Out-Null
  AQ notify-landing -Branch dev -Sha 'cccccccccccc' | Out-Null
  $e = Json (AQ release-end -State failed)
  Check 'failed run never auto-starts the next' ($e.next -eq '') ($e | ConvertTo-Json -Compress)
  # dead release process -> failed on next read
  $holder = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -PassThru -WindowStyle Hidden
  $rf = AQ release-begin -Target api -Sha $sha2 -Follow dev -OwnerPid $holder.Id
  Stop-Process -Id $holder.Id -Force; Start-Sleep -Milliseconds 300
  $st = Json (AQ status -Json)
  Check 'dead release process -> failed' ((@($st.releases) | Where-Object target -eq 'api').state -eq 'failed')
  Remove-Item Env:AGENTQ_RELEASE_FILE
  AQ release-phase -Phase anything | Out-Null
  Check 'release-phase outside a run is a no-op exit 0' ($code -eq 0)

  # --- landing queue -----------------------------------------------------------------------
  # topic branch with 2 commits, one already upstream as a cherry-pick (dedupe), CHANGELOG conflict
  git -C $repo fetch -q origin
  git -C $repo branch -q topic origin/dev
  $tw = Join-Path $tmp 'topic'
  git -C $repo worktree add -q $tw topic 2>$null
  git -C $tw config user.email t@t; git -C $tw config user.name t
  Set-Content (Join-Path $tw 'dup.txt') 'dup'; git -C $tw add dup.txt; git -C $tw commit -qm 'dup'
  $dup = (git -C $tw rev-parse HEAD).Trim()
  Add-Content (Join-Path $tw 'CHANGELOG.md') '- topic entry'; Set-Content (Join-Path $tw 't.txt') 't'; git -C $tw add CHANGELOG.md t.txt; git -C $tw commit -qm 'topic work'
  git -C $tw push -q origin topic 2>$null
  # upstream: picks dup + its own CHANGELOG entry
  git -C $repo cherry-pick -q $dup 2>$null
  Add-Content (Join-Path $repo 'CHANGELOG.md') '- upstream entry'; git -C $repo add CHANGELOG.md; git -C $repo commit -qm 'upstream log'
  git -C $repo push -q origin dev 2>$null
  # a release following dev in a safe phase -> landing must preempt it
  $rf = AQ release-begin -Target web -Sha (git -C $repo rev-parse HEAD) -Follow dev -OwnerPid $PID
  $o = AQ land -Branch topic -Onto dev -Purpose 'land topic'
  Check 'land exits 0' ($code -eq 0) $o
  git -C $repo fetch -q origin
  $files = @(git -C $repo ls-tree --name-only origin/dev)
  Check 'landed content on origin/dev' ($files -contains 't.txt')
  $cl = (git -C $repo show origin/dev:CHANGELOG.md) -join "`n"
  Check 'CHANGELOG union keeps both entries, no markers' ($cl -match 'topic entry' -and $cl -match 'upstream entry' -and $cl -notmatch '<<<<<<<') $cl
  Check 'dedupe: dup commit not picked twice' (@(git -C $repo log origin/dev --format=%s | Where-Object { $_ -eq 'dup' }).Count -eq 1)
  Check 'land notified the release (preempt)' ($o -match 'web:preempt') $o
  Check 'land slot lease released' (-not (Test-Path (Join-Path $env:AGENTQ_HOME 'leases\repo\land.json')))
  $o = AQ land -Branch topic -Onto dev
  Check 'second land = already landed, exit 0' ($code -eq 0 -and $o -match 'already on origin/dev') $o
  # conflict on a non-CHANGELOG file -> exit 5, nothing pushed
  Set-Content (Join-Path $tw 'a.txt') 'topic-a'; git -C $tw commit -qam 'topic a'; git -C $tw push -q origin topic 2>$null
  git -C $repo pull -q --no-rebase origin dev 2>$null
  Set-Content (Join-Path $repo 'a.txt') 'upstream-a'; git -C $repo commit -qam 'upstream a'; git -C $repo push -q origin dev 2>$null
  $before = (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0]
  $o = AQ land -Branch topic -Onto dev
  $after = (git -C $repo ls-remote origin refs/heads/dev).Split("`t")[0]
  Check 'real conflict -> exit 5, names file' ($code -eq 5 -and $o -match 'a.txt') $o
  Check 'nothing pushed on conflict' ($before -eq $after)
  $o = AQ land -Branch topic -Onto dev -Gate 'exit 9'
  Check 'gate is only reached after picks (conflict still 5)' ($code -eq 5)
} finally {
  Pop-Location
  foreach ($v in 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_SESSION', 'AGENTQ_RELEASE_FILE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}

# --- journal rows must not read a variable no scope defines (2026-12-17) --------------------------------
# MEASURED: a land-machinery journal row once read `$narrowed`, a wave-local that existed only on another
# path - StrictMode killed it at runtime and nothing textual caught it. A per-row regex guard covers the two
# machinery rows; this one covers EVERY literal `Write-Journal @{...}` row in agentq-v2.ps1, parsed with the
# PowerShell AST: each variable a row reads must be assigned textually EARLIER in v2 (assignment, param,
# foreach iterator, ++/--), or be assigned in the launcher agentq.ps1 (v2 is dot-sourced into it and its
# option block runs before any verb), or be an automatic/injected name. A name neither file assigns is the
# incident class. Non-literal rows (`Write-Journal $j`, 1 today) are counted and PINNED, so a new one must
# be a deliberate edit. Non-vacuity is proven every run by an internal mutation on a real row.
function Get-JournalOrderFindings([string]$Source, [hashtable]$OuterNames) {
  $tk = $null; $er = $null
  $tree = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$tk, [ref]$er)
  if ($er.Count) { throw "parse errors: $($er.Count)" }
  $exempt = @('_', 'null', 'true', 'false', 'args', 'input', 'this', 'PSItem', 'PSCmdlet', 'MyInvocation', 'MyCommand',
    'PSScriptRoot', 'PSCommandPath', 'PSBoundParameters', 'LASTEXITCODE', 'Error', 'Host', 'PSDefaultParameterValues', 'PID', '?', '^', '$')
  $defs = @()
  foreach ($a in $tree.FindAll({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
    $lhs = $a.Left
    while ($lhs -is [System.Management.Automation.Language.ConvertExpressionAst] -or $lhs -is [System.Management.Automation.Language.ParenExpressionAst]) {
      $lhs = if ($lhs -is [System.Management.Automation.Language.ConvertExpressionAst]) { $lhs.Child } else { $lhs.Pipeline }
    }
    if ($lhs -is [System.Management.Automation.Language.VariableExpressionAst]) { $defs += [pscustomobject]@{ name = $lhs.VariablePath.UserPath; pos = $lhs.Extent.StartOffset } }
  }
  foreach ($a in $tree.FindAll({ param($x) $x -is [System.Management.Automation.Language.UnaryExpressionAst] }, $true)) {
    if ($a.TokenKind -in 'PostfixPlusPlus', 'PrefixPlusPlus', 'PostfixMinusMinus', 'PrefixMinusMinus' -and $a.Child -is [System.Management.Automation.Language.VariableExpressionAst]) {
      $defs += [pscustomobject]@{ name = $a.Child.VariablePath.UserPath; pos = $a.Child.Extent.StartOffset }
    }
  }
  foreach ($a in $tree.FindAll({ param($x) $x -is [System.Management.Automation.Language.ParameterAst] }, $true)) {
    $defs += [pscustomobject]@{ name = $a.Name.VariablePath.UserPath; pos = $a.Extent.StartOffset }
  }
  foreach ($a in $tree.FindAll({ param($x) $x -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)) {
    $defs += [pscustomobject]@{ name = $a.Variable.VariablePath.UserPath; pos = $a.Variable.Extent.StartOffset }
  }
  $rows = @($tree.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq 'Write-Journal' }, $true))
  $bad = @(); $nonLiteral = 0; $literal = 0
  foreach ($row in $rows) {
    $ht = $row.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.HashtableAst] } | Select-Object -First 1
    if (-not $ht) { $nonLiteral++; continue }
    $literal++
    foreach ($v in $ht.FindAll({ param($x) $x -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)) {
      $n = $v.VariablePath.UserPath
      if ($n -like 'env:*' -or $n -like 'script:*' -or $n -like 'global:*' -or $n -like 'local:*') { continue }
      if ($exempt -contains $n) { continue }
      if (@($defs | Where-Object { $_.name -eq $n -and $_.pos -lt $row.Extent.StartOffset }).Count) { continue }
      if ($OuterNames.ContainsKey($n)) { continue }
      $bad += "line $($row.Extent.StartLineNumber): `$$n"
    }
  }
  [pscustomobject]@{ rows = $rows.Count; literal = $literal; nonLiteral = $nonLiteral; unresolved = @($bad | Select-Object -Unique) }
}
$v2Path = (Resolve-Path (Join-Path $PSScriptRoot '..\bin\agentq-v2.ps1')).Path
$outerNames = @{}
$ltk = $null; $ler = $null
$launcherTree = [System.Management.Automation.Language.Parser]::ParseFile($Aq, [ref]$ltk, [ref]$ler)
if ($ler.Count) { Write-Host "FAIL launcher agentq.ps1 does not parse ($($ler.Count) error(s))" -ForegroundColor Red; $fail++ }
else {
  foreach ($a in $launcherTree.FindAll({ param($x) $x -is [System.Management.Automation.Language.ParameterAst] }, $true)) { $outerNames[$a.Name.VariablePath.UserPath] = $true }
  foreach ($a in $launcherTree.FindAll({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
    $lhs = $a.Left
    while ($lhs -is [System.Management.Automation.Language.ConvertExpressionAst] -or $lhs -is [System.Management.Automation.Language.ParenExpressionAst]) {
      $lhs = if ($lhs -is [System.Management.Automation.Language.ConvertExpressionAst]) { $lhs.Child } else { $lhs.Pipeline }
    }
    if ($lhs -is [System.Management.Automation.Language.VariableExpressionAst]) { $outerNames[$lhs.VariablePath.UserPath] = $true }
  }
  foreach ($a in $launcherTree.FindAll({ param($x) $x -is [System.Management.Automation.Language.ForEachStatementAst] }, $true)) { $outerNames[$a.Variable.VariablePath.UserPath] = $true }
}
$src = Get-Content -Raw -LiteralPath $v2Path
$find = Get-JournalOrderFindings $src $outerNames
Check 'every variable a journal row reads is defined in v2 earlier, or in the launcher scope' ($find.unresolved.Count -eq 0) ($find.unresolved -join '; ')
Check 'the journal-order guard is not vacuous: at least 100 literal rows inspected' ($find.literal -ge 100) "literal=$($find.literal) rows=$($find.rows)"
Check 'non-literal journal rows stay pinned at the known 1 (Write-Journal $j)' ($find.nonLiteral -eq 1) "nonLiteral=$($find.nonLiteral)"
$mutated = $src.Replace("Write-Journal @{ event = 'lease-dead-takeover';", "Write-Journal @{ event = 'lease-dead-takeover'; waveOnlyProbe = `$waveOnlyProbe;")
$mutFind = Get-JournalOrderFindings $mutated $outerNames
Check 'mutation arm: a row reading a never-assigned variable is REPORTED with its name' `
  (($mutated -ne $src) -and (@($mutFind.unresolved | Where-Object { $_ -match '\$waveOnlyProbe$' }).Count -ge 1)) `
  ("mutation anchor gone or not reported: " + ($mutFind.unresolved -join '; '))

if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
