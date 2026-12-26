param([string]$Tool, [string]$Agentq)
# Scenario tests for shared-clone-janitor.ps1 on throwaway repos under %TEMP%.
# No network and no real repo: every scenario builds its own bare origin + clone, and the log, the backup
# root, the coord root (journal + agentq queues), the agentq config and AGENTQ_HOME are all redirected
# into the scratch dir - nothing here can touch ~/.codai or a real shared clone.
#
# It exercises the REAL agentq publish (-Apply scenarios), because that is the sanctioned fallback the
# janitor shells out to; the publish child inherits the scratch AGENTQ_HOME / AGENTQ_CONFIG set below.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
# Next to the test (the installed ~/.copilot/bin copy), else ../bin (the repo, run with no -Tool).
$tool = if ($Tool) { $Tool }
  elseif (Test-Path (Join-Path $PSScriptRoot 'shared-clone-janitor.ps1')) { Join-Path $PSScriptRoot 'shared-clone-janitor.ps1' }
  else { Join-Path (Split-Path $PSScriptRoot -Parent) 'bin\shared-clone-janitor.ps1' }
$agentq = if ($Agentq) { $Agentq } else { Join-Path $HOME '.copilot\bin\agentq.ps1' }
if (-not (Test-Path -LiteralPath $tool)) { throw "test: tool not found: $tool" }
if (-not (Test-Path -LiteralPath $agentq)) { throw "test: agentq not found: $agentq" }
$root = Join-Path ([IO.Path]::GetTempPath()) ("scj-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $root | Out-Null

$env:SHARED_CLONE_JANITOR_LOG = Join-Path $root 'janitor.log'
$env:SHARED_CLONE_JANITOR_BACKUP = Join-Path $root 'backups'
$env:SHARED_CLONE_JANITOR_PARK = Join-Path $root 'parked'
$env:SHARED_CLONE_JANITOR_COORD = Join-Path $root 'coord'
$env:SHARED_CLONE_JANITOR_AGENTQ = $agentq
$env:AGENTQ_HOME = Join-Path $root 'coord'
$env:AGENTQ_CONFIG = Join-Path $root 'agentq-config.json'
# The owner gate shells out to the REAL who-owns-file.ps1; temp repos are in no session store, but a
# per-scenario stub (scenario K) is the only deterministic way to exercise both verdicts. Default off here.
$env:SHARED_CLONE_JANITOR_OWNER_CHECK = 'off'
# A stale expectation left by the shell that runs the tests must not leak into the publish child.
Remove-Item Env:\AGENTQ_EXPECT_REPO -ErrorAction SilentlyContinue
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'
$env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
$fail = 0
function Ok([bool]$c, [string]$m) { if ($c) { "PASS $m" } else { "FAIL $m"; $script:fail++ } }
function OkText([string]$text, [string]$pat, [string]$m) { Ok ($text -match $pat) $m }
function W([string]$f, [string]$t) { [IO.File]::WriteAllText($f, $t) }
function Age([string]$f, [int]$h = 10) { (Get-Item -LiteralPath $f).LastWriteTime = (Get-Date).AddHours(-$h) }

# The janitor decides from the CONFIG (sharedCloneModeRepos), never from a flag, so every scenario
# writes its own config first. `refuse` is what makes a repo a janitor target.
function Write-Cfg([hashtable]$modes, [string[]]$repos) {
  $doc = [ordered]@{
    sharedCloneMode      = 'warn'
    sharedCloneModeRepos = $modes
    autosync             = [ordered]@{ daemons = @('git-autosync'); repos = @($repos) }
  }
  W $env:AGENTQ_CONFIG ($doc | ConvertTo-Json -Depth 5)
}
# A bare origin + a clone whose PARENT holds the `.wt\<leaf>` slots dir the janitor requires.
function New-Repo([string]$leaf, [switch]$NoSlots) {
  $o = Join-Path $root "$leaf-origin.git"
  git init -q --bare -b main $o
  $a = Join-Path $root $leaf
  git init -q -b main $a
  W (Join-Path $a 'base.txt') "base`nkeep`n"
  git -C $a add base.txt; git -C $a commit -qm base
  git -C $a remote add origin $o; git -C $a push -q -u origin main
  $a = (Resolve-Path -LiteralPath $a).Path
  if (-not $NoSlots) { New-Item -ItemType Directory -Force (Join-Path (Split-Path $a -Parent) ('.wt' + [IO.Path]::DirectorySeparatorChar + $leaf)) | Out-Null }
  @{ o = $o; a = $a; leaf = $leaf }
}
# One run, both the exit code and the (merged stdout+stderr) text: the second run would see a tree the
# first one already acted on.
function RunJ([string[]]$x) {
  $out = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $tool @x 2>&1 | ForEach-Object { "$_" })
  @{ code = $LASTEXITCODE; text = ($out -join "`n") }
}
# The unary comma matters: a function that emits an empty @() actually returns $null (the pipeline drops
# an empty array), so `(Dirty $r).Count` would throw under StrictMode. `,@(...)` keeps it an array.
function Dirty([string]$p) { ,@(git -C $p -c core.quotepath=off status --porcelain -uall 2>$null | ForEach-Object { "$_" }) }
# The bare origin is read with --git-dir, never `git -C`: under safe.bareRepository=explicit (the Copilot
# app's shell sets it through GIT_CONFIG_*) `git -C <bare>` refuses, so every count read 0. Section A then
# went red, and every "nothing was published" check passed without looking (2026-12-19).
function PublishRefs([string]$o) { ,@(git --git-dir=$o for-each-ref --format='%(refname)' refs/heads/publish 2>$null | ForEach-Object { "$_" }) }
function SalvageRefs([string]$o) { ,@(git --git-dir=$o for-each-ref --format='%(refname)' refs/heads/salvage 2>$null | ForEach-Object { "$_" }) }
function ParkManifests([string]$leaf) { ,@(Get-ChildItem -LiteralPath (Join-Path $env:SHARED_CLONE_JANITOR_PARK $leaf) -Recurse -Filter 'SALVAGE.json' -ErrorAction SilentlyContinue) }
function InRef([string]$o, [string]$ref, [string]$file) { (@(& git --git-dir=$o show "${ref}:${file}" 2>$null) -join "`n") }
function Stashes([string]$p) { ,@(git -C $p stash list 2>$null | ForEach-Object { "$_" }) }
function Backups([string]$leaf) { ,@(Get-ChildItem -LiteralPath (Join-Path $env:SHARED_CLONE_JANITOR_BACKUP $leaf) -Recurse -Filter manifest.json -ErrorAction SilentlyContinue) }
function JEvents([string]$name) {
  $f = Join-Path $root 'coord\journal.jsonl'
  if (-not (Test-Path -LiteralPath $f)) { return ,@() }
  ,@(Get-Content -LiteralPath $f | Where-Object { $_ -and $_.Trim() } |
    ForEach-Object { ConvertFrom-Json -AsHashtable $_ } |
    # ContainsKey first: under StrictMode a hashtable property access on a missing key throws, and
    # agentq's own journal lines (same file) carry neither `tool` nor `repo`.
    Where-Object { $_.ContainsKey('tool') -and $_.ContainsKey('repo') -and $_.tool -eq 'shared-clone-janitor' -and $_.repo -eq $name } |
    ForEach-Object { "$($_.event)" })
}

# ---- A: the hand fix, automated: publish the debris, then clean exactly those paths
$a = New-Repo 'scj-a'
Write-Cfg @{ 'scj-a' = 'refuse' } @($a.a)
W (Join-Path $a.a 'base.txt') "edited-by-nobody`n"
Age (Join-Path $a.a 'base.txt')
# (2026-12-16) the clean step is OPT-IN (owner rule: nothing may leave a shared clone), so the section that
# pins the CLEAN behaviour asks for it explicitly. The DEFAULT is pinned by A2 right below.
$r = RunJ @('-Repo', $a.a, '-Apply', '-CleanDirty', '-LiveWriterSec', '0')
Ok ($r.code -eq 0) 'A exit 0 when it acted'
Ok ((Dirty $a.a).Count -eq 0) 'A worktree clean after the clean step'
$refs = PublishRefs $a.o
Ok ($refs.Count -eq 1) "A exactly one publish topic on origin (got $($refs.Count))"
# The topic lives on the bare origin (the clone only has it as refs/remotes/origin/...).
if ($refs.Count -eq 1) { Ok ((InRef $a.o $refs[0] 'base.txt') -eq 'edited-by-nobody') 'A the topic holds the salvaged content' }
$st = Stashes $a.a
Ok ($st.Count -eq 1) 'A exactly one stash'
if ($st.Count -eq 1) { OkText $st[0] 'shared-clone-janitor scj-a' 'A the stash message names the repo and the session' }
$bk = Backups 'scj-a'
Ok ($bk.Count -eq 1) 'A one backup manifest'
if ($bk.Count -eq 1) {
  $dir = Split-Path $bk[0].FullName -Parent
  $man = Get-Content -LiteralPath $bk[0].FullName -Raw | ConvertFrom-Json
  Ok (($man.count -eq 1) -and ($man.paths[0].path -eq 'base.txt')) 'A the manifest lists the dirty path'
  Ok ((Get-Content -LiteralPath (Join-Path $dir 'base.txt') -Raw) -eq "edited-by-nobody`n") 'A the backup holds the content as it was'
}
$ev = JEvents 'scj-a'
Ok ($ev -contains 'backup' -and $ev -contains 'published' -and $ev -contains 'cleaned') "A journaled backup+published+cleaned (got $($ev -join ','))"
OkText (Get-Content -LiteralPath $env:SHARED_CLONE_JANITOR_LOG -Raw) 'published 1 path\(s\) as origin/publish/' 'A the log line records the publish'
# A (2026-11-28): the salvage commit must ALSO be on a well-known durable ref with a discoverable
# manifest, so an agent that never heard of the pass can find a file that was moved out of the shared
# clone (before this, it lived ONLY on the throwaway origin/publish/<session>-<ts> ref and read as gone).
$srefs = SalvageRefs $a.o
Ok ($srefs.Count -eq 1) "A exactly one salvage ref on origin (got $($srefs.Count))"
if ($srefs.Count -eq 1) {
  OkText $srefs[0] '^refs/heads/salvage/scj-a/\d{8}-\d{6}$' 'A the salvage ref is the well-known <repo>/<ts> form'
  Ok ((InRef $a.o $srefs[0] 'base.txt') -eq 'edited-by-nobody') 'A the salvage ref holds the salvaged content'
}
$pm = ParkManifests 'scj-a'
Ok ($pm.Count -eq 1) 'A one SALVAGE.json manifest'
if ($pm.Count -eq 1) {
  $sj = Get-Content -LiteralPath $pm[0].FullName -Raw | ConvertFrom-Json
  Ok ($sj.sha -and $sj.sha.Length -eq 40) 'A the manifest names the full commit sha'
  Ok ($sj.salvageRef -like 'refs/heads/salvage/scj-a/*') 'A the manifest names the salvage ref'
  Ok ($sj.paths -contains 'base.txt') 'A the manifest lists the salvaged path'
  Ok ((InRef $a.o $sj.salvageRef 'base.txt') -eq 'edited-by-nobody') 'A the manifest ref really holds the content'
}
Ok ((JEvents 'scj-a') -contains 'salvaged') 'A journaled salvaged'

# ---- A2 (2026-12-16, OWNER RULE): with NO -CleanDirty the pass SALVAGES and KEEPS. Nothing may ever leave
#      the working tree of a shared clone - this is the fix for "files keep disappearing while an agent
#      works". The salvage must still be complete (topic + salvage ref + on-disk backup), so the pass stays
#      useful; only the removal is opt-in. MUTATION: pass -CleanDirty and the file goes (section A proves it).
$a2 = New-Repo 'scj-a2'
Write-Cfg @{ 'scj-a2' = 'refuse' } @($a2.a)
W (Join-Path $a2.a 'base.txt') "must-survive`n"
Age (Join-Path $a2.a 'base.txt')
$r2 = RunJ @('-Repo', $a2.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r2.code -eq 0) 'A2 exit 0 when it salvaged and kept'
Ok ((Dirty $a2.a).Count -eq 1) 'A2 the file is KEPT in the tree (the owner rule)'
Ok ((Stashes $a2.a).Count -eq 0) 'A2 no stash was taken, so nothing left the tree'
Ok ((Get-Content -LiteralPath (Join-Path $a2.a 'base.txt') -Raw) -eq "must-survive`n") 'A2 the bytes are untouched'
Ok ((PublishRefs $a2.o).Count -eq 1) 'A2 the salvage topic was still published (the pass stayed useful)'
Ok ((JEvents 'scj-a2') -contains 'backup' -and (JEvents 'scj-a2') -contains 'published') "A2 journaled the salvage (got $((JEvents 'scj-a2') -join ','))"
Ok ((JEvents 'scj-a2') -contains 'salvaged-kept') 'A2 journaled salvaged-kept, not cleaned'

# ---- A3 (2026-12-25, the re-salvage loop): A2's dirty set, unchanged, is NOT salvaged again. The owner rule keeps the
#      bytes in the tree, so every later tick found them and salvaged them anew - 63 salvages for 13 distinct contents
#      on 2026-12-24, each a backup, a publish topic, a salvage ref and a SALVAGE.json. MUTATION: drop the dedupe and
#      A3b/A3c fail (a second topic, ref, backup and manifest per pass).
$r3 = RunJ @('-Repo', $a2.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r3.code -eq 0) 'A3 exit 0 when these bytes were already salvaged'
OkText $r3.text 'already salvaged' 'A3 the pass says so'
Ok ((PublishRefs $a2.o).Count -eq 1 -and (SalvageRefs $a2.o).Count -eq 1) "A3b no second publish topic or salvage ref (got $((PublishRefs $a2.o).Count) / $((SalvageRefs $a2.o).Count))"
Ok ((Backups 'scj-a2').Count -eq 1 -and (ParkManifests 'scj-a2').Count -eq 1) "A3c no second backup or SALVAGE.json (got $((Backups 'scj-a2').Count) / $((ParkManifests 'scj-a2').Count))"
$r4 = RunJ @('-Repo', $a2.a, '-Apply', '-LiveWriterSec', '0')
$dd = @(JEvents 'scj-a2' | Where-Object { $_ -eq 'salvage-dedup' })
Ok ($r4.code -eq 0 -and $dd.Count -eq 1) "A3d two repeats journal salvage-dedup ONCE (got $($dd.Count))"
Ok ((Get-Content -LiteralPath (Join-Path $a2.a 'base.txt') -Raw) -eq "must-survive`n") 'A3e the bytes are still untouched in the tree'
W (Join-Path $a2.a 'base.txt') "must-survive v2`n"
Age (Join-Path $a2.a 'base.txt')
$r5 = RunJ @('-Repo', $a2.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r5.code -eq 0 -and (PublishRefs $a2.o).Count -eq 2 -and (SalvageRefs $a2.o).Count -eq 2) "A3f new bytes are new work: salvaged again (topics $((PublishRefs $a2.o).Count), refs $((SalvageRefs $a2.o).Count))"

# ---- B: a path written seconds ago belongs to a live writer -> skip, touch nothing
$b = New-Repo 'scj-b'
Write-Cfg @{ 'scj-b' = 'refuse' } @($b.a)
W (Join-Path $b.a 'base.txt') "someone-just-saved-this`n"
$r = RunJ @('-Repo', $b.a, '-Apply')
Ok ($r.code -eq 3) 'B exit 3 for a skip'
OkText $r.text 'a live writer' 'B the reason names the live writer'
Ok ((Dirty $b.a).Count -eq 1) 'B the tree was left alone'
Ok ((PublishRefs $b.o).Count -eq 0) 'B nothing was published'
Ok ((Backups 'scj-b').Count -eq 0) 'B no backup was taken before the gate'

# ---- C: the default (and -WhatIf) is a dry run
$c = New-Repo 'scj-c'
Write-Cfg @{ 'scj-c' = 'refuse' } @($c.a)
W (Join-Path $c.a 'base.txt') "dry-run-must-not-touch-this`n"
Age (Join-Path $c.a 'base.txt')
$r = RunJ @('-Repo', $c.a, '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'C exit 3: a dry run that would have acted'
OkText $r.text 'dry run: nothing was touched' 'C it says nothing was touched'
OkText $r.text 'would run' 'C the plan says what it would run'
OkText $r.text 'would run:  pwsh .* publish' 'C the plan shows the publish command'
Ok ((Dirty $c.a).Count -eq 1) 'C the tree is still dirty'
Ok ((PublishRefs $c.o).Count -eq 0) 'C nothing was published'
Ok ((Backups 'scj-c').Count -eq 0) 'C no backup in a dry run'
$r = RunJ @('-Repo', $c.a, '-LiveWriterSec', '0', '-WhatIf')
Ok ($r.code -eq 3) 'C -WhatIf behaves exactly like the default'

# ---- D: a large dirty set is a live agent, not debris
$d = New-Repo 'scj-d'
Write-Cfg @{ 'scj-d' = 'refuse' } @($d.a)
1..3 | ForEach-Object { W (Join-Path $d.a "f$_.txt") "x$_`n"; Age (Join-Path $d.a "f$_.txt") }
$r = RunJ @('-Repo', $d.a, '-Apply', '-LiveWriterSec', '0', '-MaxFiles', '2')
Ok ($r.code -eq 3) 'D exit 3'
OkText $r.text 'too-many' 'D the reason names too-many'
Ok ((Dirty $d.a).Count -eq 3) 'D all three paths are still dirty'
Ok ((PublishRefs $d.o).Count -eq 0) 'D nothing was published'

# ---- E: a linked worktree (a leased slot) is exactly where agents are supposed to be dirty
$e = New-Repo 'scj-e'
Write-Cfg @{ 'scj-e' = 'refuse' } @($e.a)
$slot = Join-Path $root 'scj-e-slot'
git -C $e.a worktree add -q --detach $slot HEAD
W (Join-Path $slot 'base.txt') "a slot edit`n"
$r = RunJ @('-Repo', $slot, '-Apply', '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'E exit 3'
OkText $r.text 'linked worktree' 'E the reason names the linked worktree'
Ok ((Dirty $slot).Count -eq 1) 'E the slot keeps its edit'
Ok ((PublishRefs $e.o).Count -eq 0) 'E nothing was published'

# ---- F: only a HELD commit ticket owns the tree. A waiter is not a writer (it is blocked precisely
#         because someone else holds the resource), and a land - held or queued - works in its own slot
#         and never writes this clone. Counting queued tickets starved the janitor on 2026-11-23: E:\gh\codai
#         refused to fast-forward for 2h44m while a permanently deep land queue made a ticket present at
#         every tick.
$f = New-Repo 'scj-f'
Write-Cfg @{ 'scj-f' = 'refuse' } @($f.a)
W (Join-Path $f.a 'base.txt') "old-enough-to-janitor`n"
Age (Join-Path $f.a 'base.txt')
$q = Join-Path $env:AGENTQ_HOME 'queues\commit_scj-f'
New-Item -ItemType Directory -Force $q | Out-Null
# F1: a QUEUED commit ticket does not own the tree -> the next gate decides
W (Join-Path $q 't1.json') '{"resource":"commit:scj-f","pid":1}'
$r = RunJ @('-Repo', $f.a, '-Apply', '-LiveWriterSec', '0', '-MaxFiles', '0')
Ok ($r.code -eq 3) 'F1 exit 3'
OkText $r.text 'too-many' 'F1 a queued (not held) commit ticket is not a skip - the next gate decides'
Ok ((Dirty $f.a).Count -eq 1) 'F1 untouched (too-many still protects it)'
# F2: a HELD commit ticket owns the tree
W (Join-Path $q 't1.json') '{"resource":"commit:scj-f","pid":1,"held":true}'
$r = RunJ @('-Repo', $f.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'F2 exit 3'
OkText $r.text 'commit ticket HELD' 'F2 the reason names the held ticket'
Ok ((Dirty $f.a).Count -eq 1) 'F2 untouched while the ticket is held'
Remove-Item -Recurse -Force $q
$r = RunJ @('-Repo', $f.a, '-Apply', '-LiveWriterSec', '0', '-MaxFiles', '0')
Ok ($r.code -eq 3) 'F2 with the ticket gone the next gate (too-many) decides'
OkText $r.text 'too-many' 'F2 the ticket gate was the only reason before'
# F3: a HELD land ticket is a note, never a skip - the land works in its own slot, not here
$lq = Join-Path $env:AGENTQ_HOME 'queues\land_scj-f'
New-Item -ItemType Directory -Force $lq | Out-Null
W (Join-Path $lq 't1.json') '{"resource":"land:scj-f","pid":1,"held":true}'
$r = RunJ @('-Repo', $f.a, '-Apply', '-LiveWriterSec', '0', '-MaxFiles', '0')
Ok ($r.code -eq 3) 'F3 exit 3'
OkText $r.text 'land works in its own slot' 'F3 a held land ticket is noted, not treated as a writer'
OkText $r.text 'too-many' 'F3 the too-many gate still decides'
Remove-Item -Recurse -Force $lq

# ---- G: only `refuse` repos are janitor targets
$g = New-Repo 'scj-g'
Write-Cfg @{ 'scj-g' = 'warn' } @($g.a)
W (Join-Path $g.a 'base.txt') "warn-mode-is-not-a-target`n"
Age (Join-Path $g.a 'base.txt')
$r = RunJ @('-Repo', $g.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'G exit 3'
OkText $r.text "is 'warn', not 'refuse'" 'G the reason quotes the mode'
Ok ((Dirty $g.a).Count -eq 1) 'G untouched'

# ---- H: the steady state is silent and exit 0
$h = New-Repo 'scj-h'
Write-Cfg @{ 'scj-h' = 'refuse' } @($h.a)
$r = RunJ @('-Repo', $h.a, '-LiveWriterSec', '0')
Ok ($r.code -eq 0) 'H exit 0 for a clean repo'
OkText $r.text 'clean: nothing uncommitted' 'H it says clean'
Ok ((Dirty $h.a).Count -eq 0) 'H the repo it reported clean really is clean'

# ---- I: a repo without a slots dir is not slot-managed -> not ours
$i = New-Repo 'scj-i' -NoSlots
Write-Cfg @{ 'scj-i' = 'refuse' } @($i.a)
W (Join-Path $i.a 'base.txt') "no-slots-here`n"
Age (Join-Path $i.a 'base.txt')
$r = RunJ @('-Repo', $i.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'I exit 3'
OkText $r.text 'no slots dir' 'I the reason names the missing slots dir'
Ok ((Dirty $i.a).Count -eq 1) 'I untouched'

# ---- J: agentq refuses a publish that would undo work landed after our base -> tree kept, backup kept
$j = New-Repo 'scj-j'
Write-Cfg @{ 'scj-j' = 'refuse' } @($j.a)
W (Join-Path $j.a 'base.txt') "base`n"            # drops 'keep': a change relative to our own HEAD
Age (Join-Path $j.a 'base.txt')
$peer = Join-Path $root 'scj-j-peer'
git clone -q $j.o $peer 2>$null
W (Join-Path $peer 'base.txt') "base`nkeep`nC`n"  # someone else lands on top of our base
git -C $peer add base.txt; git -C $peer commit -qm peer; git -C $peer push -q origin main
$r = RunJ @('-Repo', $j.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'J exit 3 (skipped, not an error)'
OkText $r.text 'publish REFUSED by agentq \(exit 5\)' 'J it reports agentq own refusal'
OkText $r.text 'nothing was stashed' 'J it says the clean step was skipped'
Ok (((Get-Content -LiteralPath (Join-Path $j.a 'base.txt') -Raw)) -eq "base`n") 'J the tree keeps its file'
Ok ((PublishRefs $j.o).Count -eq 0) 'J nothing was pushed'
Ok ((Backups 'scj-j').Count -eq 1) 'J the pre-publish backup is kept'
Ok ((JEvents 'scj-j') -contains 'publish-refused') 'J journaled publish-refused'
Ok ((JEvents 'scj-j') -notcontains 'cleaned') 'J never journaled cleaned'

# ---- K: a live AGENT SESSION that owns a path is never salvaged, however old its mtime (2026-11-29).
# A path its session touched in the last 6 h is not debris - the janitor must coordinate, not steal. This
# is the gate the tool lacked: before it, 90 cleans / 114 stashes in codai moved files out from under agents.
$k = New-Repo 'scj-k'
Write-Cfg @{ 'scj-k' = 'refuse' } @($k.a)
W (Join-Path $k.a 'base.txt') "an-agent-is-still-editing-this`n"
Age (Join-Path $k.a 'base.txt') 10
# a stub whose exit code IS the owner verdict: 3 = an active session owns it, 0 = nobody.
$stub = Join-Path $root 'owner-stub.ps1'
W $stub "exit 3`n"
$env:SHARED_CLONE_JANITOR_OWNER_CHECK = $stub
$r = RunJ @('-Repo', $k.a, '-Apply', '-LiveWriterSec', '0')
Ok ($r.code -eq 3) 'K exit 3 when a live session owns the path'
OkText $r.text 'a live agent session owns' 'K the reason names the owning session'
Ok ((Dirty $k.a).Count -eq 1) 'K the tree is left alone'
Ok ((PublishRefs $k.o).Count -eq 0) 'K nothing was published'
Ok ((Backups 'scj-k').Count -eq 0) 'K no backup was taken before the gate'
Ok ((Stashes $k.a).Count -eq 0) 'K nothing was stashed'
Ok ((JEvents 'scj-k') -contains 'skipped') 'K journaled skipped'
# once nobody owns it, the very same repo is salvaged and cleaned
W $stub "exit 0`n"
$r = RunJ @('-Repo', $k.a, '-Apply', '-CleanDirty', '-LiveWriterSec', '0')
Ok ($r.code -eq 0) 'K exit 0 once the owner is gone'
Ok ((Dirty $k.a).Count -eq 0) 'K the path is salvaged + cleaned'
Ok ((Stashes $k.a).Count -eq 1) 'K exactly one stash now'
$env:SHARED_CLONE_JANITOR_OWNER_CHECK = 'off'

# ---- L: retention - drop a janitor stash ONLY when its backup still verifies (2026-11-29). The backup the
#         SAME pass wrote is the durability proof (sha256 per path), so a drop never removes the only copy.
$l = New-Repo 'scj-l'
Write-Cfg @{ 'scj-l' = 'refuse' } @($l.a)
function Write-Manifest([string]$leaf, [string]$ts, [string]$rel, [string]$content) {
  $dir = Join-Path (Join-Path $env:SHARED_CLONE_JANITOR_BACKUP $leaf) $ts
  New-Item -ItemType Directory -Force $dir | Out-Null
  $tgt = Join-Path $dir $rel
  W $tgt $content
  $sha = (Get-FileHash -LiteralPath $tgt -Algorithm SHA256).Hash.ToLowerInvariant()
  $doc = [ordered]@{ repo = $leaf; at = $ts; paths = @([ordered]@{ path = $rel; present = $true; deleted = $false; sha256 = $sha }) }
  W (Join-Path $dir 'manifest.json') ($doc | ConvertTo-Json -Depth 4)
}
# a janitor-style stash whose backup verifies -> droppable
W (Join-Path $l.a 'base.txt') "salvaged-newer`n"
Write-Manifest 'scj-l' '20260101-000000' 'base.txt' "salvaged-newer`n"
& git -C $l.a stash push -u -m 'shared-clone-janitor scj-l 20260101-000000: published by t' 2>$null | Out-Null
Ok ((Stashes $l.a).Count -eq 1) 'L a janitor stash was created'
# a janitor-style stash whose backup is MISSING -> kept
W (Join-Path $l.a 'base.txt') "no-backup-here`n"
& git -C $l.a stash push -u -m 'shared-clone-janitor scj-l 20260102-000000: published by t' 2>$null | Out-Null
Ok ((Stashes $l.a).Count -eq 2) 'L two janitor stashes exist'
# dry run drops nothing
$r = RunJ @('-Repo', $l.a, '-Prune')
Ok ($r.code -eq 0) 'L dry-run prune exit 0'
Ok ((Stashes $l.a).Count -eq 2) 'L dry run dropped nothing'
OkText $r.text 'would drop 1, keep 1' 'L the dry run plans one drop and one keep'
# apply
$r = RunJ @('-Repo', $l.a, '-Prune', '-Apply')
Ok ($r.code -eq 0) 'L prune apply exit 0'
Ok ((Stashes $l.a).Count -eq 1) 'L exactly the verified stash was dropped'
OkText ((Stashes $l.a) -join "`n") '20260102-000000' 'L the unverified stash is kept'
Ok ((JEvents 'scj-l') -contains 'janitor-prune') 'L journaled janitor-prune'
# the backup (the proof) is NOT deleted by the prune
Ok (Test-Path (Join-Path (Join-Path $env:SHARED_CLONE_JANITOR_BACKUP 'scj-l') '20260101-000000\manifest.json')) 'L the backup that proved durability is kept'

# The verdict is $fail. A handle still open on the fixture at cleanup is the box, not the code (2026-12-26: exit 1
# with 103/103 PASS under load, the scj-* root left with 96 files), so the removal must not throw under 'Stop'.
Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
