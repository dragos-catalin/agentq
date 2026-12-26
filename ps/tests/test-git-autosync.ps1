param([string]$Tool)
# Scenario tests for git-autosync.ps1 on throwaway repos under %TEMP%.
$ErrorActionPreference = 'Stop'
# Next to the test (the installed ~/.copilot/bin copy), else ../bin (the repo, run with no -Tool).
$tool = if ($Tool) { $Tool }
  elseif (Test-Path (Join-Path $PSScriptRoot 'git-autosync.ps1')) { Join-Path $PSScriptRoot 'git-autosync.ps1' }
  else { Join-Path (Split-Path $PSScriptRoot -Parent) 'bin\git-autosync.ps1' }
$root = Join-Path ([IO.Path]::GetTempPath()) ("gas-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory $root | Out-Null
$env:GIT_AUTOSYNC_LOG = Join-Path $root 'autosync.log'
$env:GIT_AUTOSYNC_PARK = Join-Path $root 'parked'
$env:GIT_AUTOSYNC_NO_NOTE = '1'
$env:GIT_AUTOSYNC_STATE = Join-Path $root 'state.json'
# The coord root holds the daemon record + the journal -Doctor writes on a verdict change; isolate it so
# no test line ever reaches the real ~/.codai/coord.
$env:GIT_AUTOSYNC_COORD = Join-Path $root 'coord'
$env:GIT_AUTOSYNC_BACKUP_URL = Join-Path $root 'backups.git'; git init -q --bare $env:GIT_AUTOSYNC_BACKUP_URL
$env:GIT_AUTOSYNC_VISIBILITY = 'private'
$env:GIT_AUTOSYNC_LAND = Join-Path $PSScriptRoot 'fake-land.ps1'
$env:FAKE_LAND_CALLS = Join-Path $root 'land-calls.txt'
$env:GIT_AUTOSYNC_LAND_DIR = Join-Path $root 'land'
$env:GIT_AUTOSYNC_OWNER_CHECK = 'off'
# Keep the fixture independent of machine policy (for example opt-in parking).
$env:AGENTQ_CONFIG = Join-Path $root 'agentq-config.json'
'{"autosync":{"parkConflictingCommits":false}}' | Set-Content -LiteralPath $env:AGENTQ_CONFIG
# replay is async: pass 1 starts the land, wait for its rc file, pass 2 collects + moves
function RunLand($r) { $c = Run $r; $d = (Get-Date).AddSeconds(90); while ((Get-Date) -lt $d -and @(Get-ChildItem $env:GIT_AUTOSYNC_LAND_DIR -Filter *.rc -ErrorAction SilentlyContinue).Count -lt (@(Get-ChildItem $env:GIT_AUTOSYNC_LAND_DIR -Filter *.ps1 -ErrorAction SilentlyContinue).Count)) { Start-Sleep 1 }; Run $r }
$env:GIT_AUTOSYNC_MUTEX = 'Local\gas-test-' + [guid]::NewGuid().ToString('N')
$env:GIT_CONFIG_COUNT = '1'; $env:GIT_CONFIG_KEY_0 = 'core.safecrlf'; $env:GIT_CONFIG_VALUE_0 = 'false'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
$fail = 0
function Ok([bool]$c, [string]$m, [string]$d = '') {
  # $d is printed only on failure: a red line that does not carry the value it judged cannot be acted on
  # from a CI log (the 13 -Doctor failure on 2026-11-27 said only that the code was not 0 or 3).
  if ($c) { "PASS $m" } elseif ($d) { "FAIL $m`n        $d"; $script:fail++ } else { "FAIL $m"; $script:fail++ }
}
function W([string]$f, [string]$t) { [IO.File]::WriteAllText($f, $t) }
function Fresh {
  $o = Join-Path $root ("o" + [guid]::NewGuid().ToString('N').Substring(0, 6)); git init -q --bare -b main $o
  $a = "$o-a"; git clone -q $o $a 2>$null; W "$a\x.txt" "1`n"; W "$a\y.txt" "y`n"
  git -C $a add -A; git -C $a commit -qm base; git -C $a push -q origin main 2>$null
  $b = "$o-b"; git clone -q $o $b 2>$null   # b = the "worktree" that pushes
  @{ o = $o; a = $a; b = $b }
}
function Push-B($r, [string]$file, [string]$text) { W "$($r.b)\$file" $text; git -C $r.b add -A; git -C $r.b commit -qm "b $file"; git -C $r.b push -q origin main 2>$null }
function Run($r, [string[]]$x = @()) { & pwsh -NoProfile -File $tool -Repo $r.a -ReplayRepos '*' @x *> $null; $LASTEXITCODE }
function Age($f) { (Get-Item $f).LastWriteTime = (Get-Date).AddHours(-10) }
function Backups($r) { @(git --git-dir $r.o for-each-ref --format='%(refname)' refs/heads/backup/shared-clone) }

# 1 behind only, unrelated dirty edit survives
$r = Fresh; Push-B $r 'x.txt' "2`n"; W "$($r.a)\y.txt" "local`n"
Ok ((Run $r) -eq 0) '1 exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '1 at origin'
Ok (((Get-Content "$($r.a)\x.txt" -Raw) -replace "`r", '') -eq "2`n") '1 incoming file updated'; Ok ((Get-Content "$($r.a)\y.txt" -Raw) -eq "local`n") '1 dirty edit kept'

# A failed fetch cannot move the clone to a locally cached upstream or claim success.
$r = Fresh; Push-B $r 'x.txt' "new`n"; git -C $r.a fetch -q
$oldHead = git -C $r.a rev-parse HEAD
git -C $r.a remote set-url origin (Join-Path $root 'unreachable.git')
$unavailable = & pwsh -NoProfile -File $tool -Repo $r.a 2>&1 | Out-String
Ok ($LASTEXITCODE -eq 3 -and $unavailable -match 'upstream freshness unverified') '1b failed fetch is an explicit refusal' $unavailable
Ok ((git -C $r.a rev-parse HEAD) -eq $oldHead) '1b cached upstream did not move HEAD'
git -C $r.a remote set-url origin $r.o
Ok ((Run $r) -eq 0 -and (git -C $r.a rev-parse HEAD) -eq (git -C $r.b rev-parse HEAD)) '1b retry after remote recovery reaches the new tip'

# 2 duplicate local commit (same patch pushed from worktree) + dirty == upstream
$r = Fresh; W "$($r.a)\x.txt" "dup`n"; git -C $r.a commit -qam 'dup local'; Push-B $r 'x.txt' "dup`n"; Push-B $r 'y.txt' "y2`n"; W "$($r.a)\y.txt" "y2`n"
Ok ((Run $r) -eq 0) '2 exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '2 at origin'
Ok (-not (git -C $r.a status --porcelain)) '2 tree clean'

# 3 real unpushed commit (agentq push deferred) -> replayed onto origin, pushed, clone moved; dirty edit kept
$r = Fresh; W "$($r.a)\y.txt" "mine`n"; git -C $r.a commit -qam 'mine'; Push-B $r 'x.txt' "3`n"; W "$($r.a)\z.txt" "wip`n"; git -C $r.a add z.txt
Ok ((RunLand $r) -eq 0) '3 landed via land'; git -C $r.a fetch -q
Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '3 at origin'
Ok ((git -C $r.a log origin/main --format=%s) -contains 'mine') '3 commit on origin'
Ok (((git -C $r.a show origin/main:x.txt) -join '') -eq '3') '3 upstream change kept'
Ok ((git -C $r.a diff --cached --name-only) -eq 'z.txt') '3 staged wip kept'
Ok (@(Get-Content $env:FAKE_LAND_CALLS -ErrorAction SilentlyContinue).Count -eq 1) '3 land called once'
# agentq's shared-clone guard refuses a land started from the clone without the override (codai drift 2026-11)
Ok ((Get-Content $env:FAKE_LAND_CALLS -Raw) -match 'shared_ok=1') '3 land runs with AGENTQ_SHARED_CLONE_COMMIT_OK'
Ok (-not (git --git-dir $r.o for-each-ref refs/heads/autosync)) '3 replay topic cleaned up'

# 3b unpushed commit that conflicts with upstream -> refuse, nothing moves
$r = Fresh; W "$($r.a)\x.txt" "mine`n"; git -C $r.a commit -qam 'mine'; $h = git -C $r.a rev-parse HEAD; Push-B $r 'x.txt' "theirs`n"
Ok ((Run $r) -eq 3) '3b refused'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '3b HEAD unchanged'

# 3c same conflict, opt-in parking (-ParkConflictingCommits / config autosync.parkConflictingCommits):
#    the commit is backed up (ref + push), dumped as a patch with a MANIFEST, and dropped, so the clone
#    moves instead of refusing until its owner rebases (2026-11-18: codai's shared main sat 15 commits
#    ahead for days and the only fix was a hand rebase nobody owned).
$r = Fresh; W "$($r.a)\x.txt" "mine`n"; git -C $r.a commit -qam 'mine'; $h = git -C $r.a rev-parse HEAD; Push-B $r 'x.txt' "theirs`n"
Ok ((Run $r @('-WhatIf', '-ParkConflictingCommits')) -eq 0) '3c what-if reports the park'
Ok ((git -C $r.a rev-parse HEAD) -eq $h) '3c what-if changes nothing'
Ok ((Run $r @('-ParkConflictingCommits')) -eq 0) '3c exit 0 with the opt-in'
Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '3c moved to upstream'
Ok ((git -C $r.a cat-file -t $h) -eq 'commit') '3c parked commit still in the object store'
Ok (@(git --git-dir $r.o for-each-ref --format='%(refname)' | Where-Object { $_ -match 'conflicts' }).Count -ge 1) '3c backup ref pushed to the remote'
$cpatches = @(Get-ChildItem -Recurse -File $env:GIT_AUTOSYNC_PARK -Filter '*.patch' | Where-Object { $_.FullName -like "*$(Split-Path $r.a -Leaf)*" })
Ok ($cpatches.Count -eq 1) '3c one patch per parked commit'
Ok ((Get-Content $cpatches[0].FullName -Raw) -match 'mine') '3c the patch carries the commit'
Ok (@(Get-ChildItem -Recurse -File $env:GIT_AUTOSYNC_PARK -Filter 'MANIFEST.tsv' | Where-Object { $_.FullName -like '*conflicts*' }).Count -ge 1) '3c MANIFEST written next to the patch'

# 4 local edit collides with incoming, edited recently -> refuse (idle gate), edit intact
$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; $h = git -C $r.a rev-parse HEAD
Ok ((Run $r) -eq 3) '4 refused'; Ok ((Get-Content "$($r.a)\x.txt" -Raw) -eq "ours`n") '4 edit intact'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '4 HEAD unchanged'

# 4p same conflict, idle 10 h -> parked: backup branch pushed with the edit, copy + manifest, upstream taken
$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; Age "$($r.a)\x.txt"
Ok ((Run $r) -eq 0) '4p exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4p at origin'
Ok (((Get-Content "$($r.a)\x.txt" -Raw) -replace "`r", '') -eq "theirs`n") '4p took upstream'
$bk = @(Backups $r); Ok ($bk.Count -eq 1) '4p backup branch on origin'
Ok ($bk.Count -eq 1 -and ((git --git-dir $r.o show "$($bk[0]):x.txt") -join '') -eq 'ours') '4p backup holds the edit'
$pf = @(Get-ChildItem -Recurse -File $env:GIT_AUTOSYNC_PARK -Filter x.txt | Where-Object { $_.FullName -like "*$(Split-Path $r.a -Leaf)*" })
Ok ($pf.Count -eq 1 -and (Get-Content $pf[0].FullName -Raw) -eq "ours`n") '4p parked copy'
Ok ($pf.Count -eq 1 -and (Test-Path (Join-Path $pf[0].DirectoryName 'MANIFEST.tsv'))) '4p manifest'

# 4m conflicting-path edit that merges cleanly -> merged result kept uncommitted, no park, even if fresh
$r = Fresh; W "$($r.a)\m.txt" "a`nb`nc`nd`ne`n"; git -C $r.a add m.txt; git -C $r.a commit -qm m; git -C $r.a push -q origin main 2>$null; git -C $r.b pull -q 2>$null
Push-B $r 'm.txt' "A`nb`nc`nd`ne`n"; W "$($r.a)\m.txt" "a`nb`nc`nd`nE`n"
Ok ((Run $r) -eq 0) '4m exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4m at origin'
Ok (((Get-Content "$($r.a)\m.txt" -Raw) -replace "`r", '') -eq "A`nb`nc`nd`nE`n") '4m merged both'
Ok (@(Backups $r).Count -eq 1) '4m backup branch on origin'

# 4s local change already contained upstream (landed later in a bigger commit) -> superseded, no park dir
$r = Fresh; Push-B $r 'x.txt' "1`nmine`nmore`n"; W "$($r.a)\x.txt" "1`nmine`n"
# Guarded read: an assertion value read from a MISSING file used to throw and kill the whole suite at
# this point, hiding every later case (10/10b twins included) - a real bug could then never be caught.
Ok ((Run $r) -eq 0) '4s exit 0'; Ok ($(if (Test-Path "$($r.a)\x.txt") { (Get-Content "$($r.a)\x.txt" -Raw) -replace "`r", '' } else { '<missing>' }) -eq "1`nmine`nmore`n") '4s took upstream'
Ok (-not (git -C $r.a status --porcelain)) '4s tree clean'

# 4x local delete vs upstream modify, idle -> parked (restored from upstream), backup present
$r = Fresh; Push-B $r 'x.txt' "up`n"; Remove-Item "$($r.a)\x.txt"
Ok ((Run $r -x '-ParkNow') -eq 0) '4x exit 0'; Ok ($(if (Test-Path "$($r.a)\x.txt") { (Get-Content "$($r.a)\x.txt" -Raw) -replace "`r", '' } else { '<missing>' }) -eq "up`n") '4x restored upstream'

# 4n dirty edit at a path upstream RENAMED away (rename detection hid it -> read-tree "not uptodate") -> parked, moved
$r = Fresh; W "$($r.a)\old.txt" "l1`nl2`nl3`nl4`nl5`nl6`n"; git -C $r.a add old.txt; git -C $r.a commit -qm o; git -C $r.a push -q origin main 2>$null; git -C $r.b pull -q 2>$null
git -C $r.b mv old.txt new.txt; W "$($r.b)\new.txt" "l1`nl2`nl3`nl4`nl5`nl6`nl7`n"; git -C $r.b add -A; git -C $r.b commit -qm mv; git -C $r.b push -q origin main 2>$null
W "$($r.a)\old.txt" "l1`nl2`nmine`nl4`nl5`nl6`n"; Age "$($r.a)\old.txt"
Ok ((Run $r) -eq 0) '4n exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4n at origin'
Ok (@(Backups $r).Count -eq 1) '4n backup branch on origin'

# 3f land fails -> refused, nothing moved, and NOT retried on the next pass (backoff); retried when upstream moves
$r = Fresh; W "$($r.a)\y.txt" "mine`n"; git -C $r.a commit -qam 'mine'; Push-B $r 'x.txt' "f`n"; $h = git -C $r.a rev-parse HEAD; Remove-Item $env:FAKE_LAND_CALLS -ErrorAction SilentlyContinue
$env:FAKE_LAND_FAIL = '1'; Ok ((RunLand $r) -eq 3) '3f refused'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '3f HEAD unchanged'
Ok ((Run $r) -eq 3) '3f second pass refused'; Ok (@(Get-Content $env:FAKE_LAND_CALLS).Count -eq 1) '3f backoff: land not retried'
Remove-Item Env:FAKE_LAND_FAIL; Push-B $r 'x.txt' "g`n"
Ok ((RunLand $r) -eq 0) '3f upstream moved -> retried and landed'; git -C $r.a fetch -q
Ok ((git -C $r.a log origin/main --format=%s) -contains 'mine') '3f commit on origin'

# 4v PUBLIC repo -> backup goes to the private backup repo, never to origin
$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; Age "$($r.a)\x.txt"
$env:GIT_AUTOSYNC_VISIBILITY = 'public'; Ok ((Run $r) -eq 0) '4v exit 0'; $env:GIT_AUTOSYNC_VISIBILITY = 'private'
Ok (@(Backups $r).Count -eq 0) '4v nothing on public origin'
$nm = Split-Path $r.a -Leaf; $br = @(git --git-dir $env:GIT_AUTOSYNC_BACKUP_URL for-each-ref --format='%(refname)' "refs/heads/$nm/")
Ok ($br.Count -eq 1) '4v backup in private backup repo'
Ok ($br.Count -eq 1 -and ((git --git-dir $env:GIT_AUTOSYNC_BACKUP_URL show "$($br[0]):x.txt") -join '') -eq 'ours') '4v backup holds the edit'
Ok (@(Get-ChildItem -Recurse -File $env:GIT_AUTOSYNC_PARK -Filter *.bundle | Where-Object { $_.FullName -like "*$nm*" }).Count -eq 1) '4v local bundle written'

# 4r unpushed commit in a NON-replay repo -> refused, nothing pushed
$r = Fresh; W "$($r.a)\y.txt" "mine`n"; git -C $r.a commit -qam 'mine'; Push-B $r 'x.txt' "r`n"; $h = git -C $r.a rev-parse HEAD
& pwsh -NoProfile -File $tool -Repo $r.a -ReplayRepos 'codai' *> $null
Ok ($LASTEXITCODE -eq 3) '4r refused'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '4r HEAD unchanged'
Ok (-not ((git --git-dir $r.o log main --format=%s) -contains 'mine')) '4r not pushed'

# 4b stale copy of an INTERMEDIATE upstream version -> superseded, moved, old blob kept
$r = Fresh; Push-B $r 'x.txt' "v1`n"; W "$($r.a)\x.txt" "v1`n"; Push-B $r 'x.txt' "v2`n"; $old = (git -C $r.a hash-object x.txt)
Ok ((Run $r) -eq 0) '4b exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4b at origin'
Ok (((Get-Content "$($r.a)\x.txt" -Raw) -replace "`r", '') -eq "v2`n") '4b took upstream'; Ok (-not (git -C $r.a status --porcelain)) '4b tree clean'
Ok ((git -C $r.a cat-file -t $old) -eq 'blob') '4b old blob kept'

# 4c dirty edit that matches NO upstream version -> still refused
$r = Fresh; Push-B $r 'x.txt' "v1`n"; Push-B $r 'x.txt' "v2`n"; W "$($r.a)\x.txt" "mine`n"; $h = git -C $r.a rev-parse HEAD
Ok ((Run $r) -eq 3) '4c refused'; Ok ((Get-Content "$($r.a)\x.txt" -Raw) -eq "mine`n") '4c edit intact'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '4c HEAD unchanged'

# 4d UNTRACKED copy of an upstream-added file (older version) -> removed, moved
$r = Fresh; Push-B $r 'n.txt' "n1`n"; W "$($r.a)\n.txt" "n1`n"; Push-B $r 'n.txt' "n2`n"
Ok ((Run $r) -eq 0) '4d exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4d at origin'
Ok (((Get-Content "$($r.a)\n.txt" -Raw) -replace "`r", '') -eq "n2`n") '4d took upstream'; Ok (-not (git -C $r.a status --porcelain)) '4d tree clean'

# 4e UNTRACKED file with unique content at an upstream-added path -> refused, file intact
$r = Fresh; Push-B $r 'n.txt' "theirs`n"; W "$($r.a)\n.txt" "mine`n"; $h = git -C $r.a rev-parse HEAD
Ok ((Run $r) -eq 3) '4e refused'; Ok ((Get-Content "$($r.a)\n.txt" -Raw) -eq "mine`n") '4e file intact'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '4e HEAD unchanged'

# 4d2 UNTRACKED copy BYTE-IDENTICAL to the target (OWNER RULE 2026-12-16): the file must not vanish; the
# move keeps it in place, now tracked, and reaches the target with a clean tree. Pinned next to 4d
# because the two paths share one loop in the tool: a fix for the older-version case that deletes the
# file again would turn this red.
$r = Fresh; Push-B $r 'n.txt' "same`n"; W "$($r.a)\n.txt" "same`n"; Push-B $r 'y.txt' "y2`n"
Ok ((Run $r) -eq 0) '4d2 exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4d2 at origin'
Ok ((Test-Path -LiteralPath "$($r.a)\n.txt")) '4d2 the identical untracked file did NOT vanish'
Ok (((Get-Content "$($r.a)\n.txt" -Raw) -replace "`r", '') -eq "same`n") '4d2 content kept'
Ok (((git -C $r.a ls-files n.txt) -join '') -eq 'n.txt') '4d2 now tracked'
Ok (-not (git -C $r.a status --porcelain)) '4d2 tree clean'

# 4f staged whitespace-only reflow (aborted commit, prettier), worktree == HEAD, upstream changes file -> moved
$r = Fresh; W "$($r.a)\t.md" "a  |  b`n"; git -C $r.a add t.md; git -C $r.a commit -qm 'tbl'; git -C $r.a push -q origin main 2>$null; git -C $r.b pull -q 2>$null
W "$($r.a)\t.md" "a | b`n"; git -C $r.a add t.md; W "$($r.a)\t.md" "a  |  b`n"; Push-B $r 't.md' "a  |  b`nnew`n"
Ok ((Run $r) -eq 0) '4f exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '4f at origin'
Ok (((Get-Content "$($r.a)\t.md" -Raw) -replace "`r", '') -eq "a  |  b`nnew`n") '4f took upstream'; Ok (-not (git -C $r.a status --porcelain)) '4f tree clean'

# 4g staged change with REAL content (not whitespace-only) -> still refused
$r = Fresh; W "$($r.a)\t.md" "a  |  b`n"; git -C $r.a add t.md; git -C $r.a commit -qm 'tbl'; git -C $r.a push -q origin main 2>$null; git -C $r.b pull -q 2>$null
Push-B $r 't.md' "theirs`n"; W "$($r.a)\t.md" "real`n"; git -C $r.a add t.md; W "$($r.a)\t.md" "a  |  b`n"; $h = git -C $r.a rev-parse HEAD
Ok ((Run $r) -eq 3) '4g refused'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '4g HEAD unchanged'; Ok (((git -C $r.a show :t.md) -join '') -eq 'real') '4g staged kept'

# 5 staged unrelated change stays staged
$r = Fresh; Push-B $r 'x.txt' "5`n"; W "$($r.a)\y.txt" "staged`n"; git -C $r.a add y.txt
Ok ((Run $r) -eq 0) '5 exit 0'; Ok ((git -C $r.a diff --cached --name-only) -eq 'y.txt') '5 still staged'

# 6 merge in progress -> skip
$r = Fresh; Push-B $r 'x.txt' "6`n"; W "$($r.a)\.git\MERGE_HEAD" (git -C $r.a rev-parse HEAD); $h = git -C $r.a rev-parse HEAD
Ok ((Run $r) -eq 3) '6 skipped'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '6 HEAD unchanged'

# 7 upstream changes MODE (100755 -> 100644) + content; local copy staged == new content but old mode
#   (core.filemode=false keeps 755 on git add) -> moved, not "would be overwritten" (agentq 2026-10-17)
$r = Fresh; git -C $r.a config core.filemode false; W "$($r.a)\m.sh" "a`n"; git -C $r.a add m.sh; git -C $r.a update-index --chmod=+x m.sh; git -C $r.a commit -qm exe; git -C $r.a push -q origin main 2>$null
git -C $r.b pull -q 2>$null; W "$($r.b)\m.sh" "b`n"; git -C $r.b add m.sh; git -C $r.b update-index --chmod=-x m.sh; git -C $r.b commit -qm noexe; git -C $r.b push -q origin main 2>$null
W "$($r.a)\m.sh" "b`n"; git -C $r.a add m.sh
Ok ((Run $r) -eq 0) '7 exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '7 at origin'
Ok (-not (git -C $r.a status --porcelain)) '7 tree clean'; Ok (((git -C $r.a ls-files -s m.sh) -split '\s+')[0] -eq '100644') '7 index mode = upstream'

# 8 local-commit-only repo (vitals policy) -> hold, no land, HEAD unchanged
$r = Fresh; W "$($r.a)\y.txt" "mine`n"; git -C $r.a commit -qam 'mine'; Push-B $r 'x.txt' "8`n"; $h = git -C $r.a rev-parse HEAD
$calls = @(Get-ChildItem $env:GIT_AUTOSYNC_LAND_DIR -Filter *.ps1 -ErrorAction SilentlyContinue).Count
Ok ((Run $r @('-LocalCommitRepos', (Split-Path $r.a -Leaf))) -eq 3) '8 held'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '8 HEAD unchanged'
Ok (@(Get-ChildItem $env:GIT_AUTOSYNC_LAND_DIR -Filter *.ps1 -ErrorAction SilentlyContinue).Count -eq $calls) '8 no land started'
Ok ((Get-Content $env:GIT_AUTOSYNC_LOG -Raw) -match 'hold: 1 local commit') '8 hold logged'

# 9 land wrappers stay in the override dir, never in the real ~/.codai/autosync-land
Ok (@(Get-ChildItem $env:GIT_AUTOSYNC_LAND_DIR -File -ErrorAction SilentlyContinue).Count -gt 0) '9 land files in override dir'
Ok (@(Get-ChildItem (Join-Path $HOME '.codai\autosync-land') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*gas-*' -or $_.Name -like 'o*-a*' }).Count -eq 0) '9 real land dir untouched'

# 10 local commit REPUBLISHED upstream by its agent (same author+subject, new date, slightly different
#    patch on a shared tracker line) -> conflicting original dropped after a verified backup, clone moves
$r = Fresh; Push-B $r 'x.txt' "other`n"
W "$($r.a)\t.md" "row: mine`n"; W "$($r.a)\y.txt" "y2`n"; git -C $r.a add -A; git -C $r.a commit -qm 'feat: L-36 thing'; $orig = git -C $r.a rev-parse HEAD
git -C $r.b pull -q 2>$null; W "$($r.b)\t.md" "row: theirs`n"; W "$($r.b)\y.txt" "y2`n"; git -C $r.b add -A; git -C $r.b commit -qm 'feat: L-36 thing' --date '2026-01-01T00:00:00'; git -C $r.b push -q origin main 2>$null
Ok ((Run $r) -eq 0) '10 exit 0'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '10 at origin'
$bk10 = @(git --git-dir $r.o for-each-ref --format='%(objectname) %(refname)' refs/heads/backup/shared-clone | Where-Object { $_ -like '*-twins-*' })
Ok ($bk10.Count -eq 1 -and $bk10[0].StartsWith($orig)) '10 original backed up on origin'
Ok ((Get-Content $env:GIT_AUTOSYNC_LOG -Raw) -match 'dropped 1 local commit\(s\) already republished upstream .*own lines kept in backup: t\.md') '10 logged with own files'
Ok (@(Get-ChildItem -Recurse $env:GIT_AUTOSYNC_PARK -Filter MANIFEST.tsv | Where-Object { $_.DirectoryName -like '*-twins' -and (Get-Content $_.FullName -Raw) -match $orig }).Count -eq 1) '10 twins manifest'
Ok (-not (git --git-dir $r.o for-each-ref refs/heads/autosync)) '10 no replay started'

# 10b same author+subject upstream, but the local commit ALSO writes a file the twin never touched -> refused
# (the twin gets its own date: made in the same second as the local commit it has the same author, date and
#  subject, which is the "replayed by hand" case of test 6 and is skipped instead of refused - seen in CI)
$r = Fresh; Push-B $r 'x.txt' "other`n"
W "$($r.a)\t.md" "row: mine`n"; W "$($r.a)\x.txt" "mine-x`n"; git -C $r.a add -A; git -C $r.a commit -qm 'feat: L-37 thing'; $h = git -C $r.a rev-parse HEAD
git -C $r.b pull -q 2>$null; W "$($r.b)\t.md" "row: theirs`n"; git -C $r.b add -A; git -C $r.b commit -qm 'feat: L-37 thing' --date '2026-01-01T00:00:00'; git -C $r.b push -q origin main 2>$null
Ok ((Run $r) -eq 3) '10b refused'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '10b HEAD unchanged'

# 11 conflicting draft idle 2 h (> 1 h default) but a live session owns it -> held, not parked.
# DR1 (owner 2026-12-04): the touch-only hold is now OPT-IN (in the always-busy shared window it held
# every repo forever); this case exercises it with GIT_AUTOSYNC_LIVE_OWNER=on, 11-DR1 pins the default.
$own = Join-Path $root 'owner-active.ps1'; [IO.File]::WriteAllText($own, 'exit 3')
$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; (Get-Item "$($r.a)\x.txt").LastWriteTime = (Get-Date).AddHours(-2); $h = git -C $r.a rev-parse HEAD
$env:GIT_AUTOSYNC_LIVE_OWNER = 'on'; $env:GIT_AUTOSYNC_OWNER_CHECK = $own
Ok ((Run $r) -eq 3) '11 held (active owner)'; Ok ((git -C $r.a rev-parse HEAD) -eq $h) '11 HEAD unchanged'; Ok ((Get-Content "$($r.a)\x.txt" -Raw) -eq "ours`n") '11 edit intact'
Ok ((Get-Content $env:GIT_AUTOSYNC_LOG -Raw) -match 'live agent session touched it') '11 reason logged'
# 11b owner check crashes / missing -> treated as active
$env:GIT_AUTOSYNC_OWNER_CHECK = Join-Path $root 'missing-check.ps1'
Ok ((Run $r) -eq 3) '11b missing check = held'
# 11c nobody active (exit 0) -> parked after 1 h idle, moved
$nob = Join-Path $root 'owner-none.ps1'; [IO.File]::WriteAllText($nob, 'exit 0'); $env:GIT_AUTOSYNC_OWNER_CHECK = $nob
Ok ((Run $r) -eq 0) '11c parked + moved'; Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '11c at origin'
# 11d edited 20 min ago -> held by the idle gate even with nobody active
$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; (Get-Item "$($r.a)\x.txt").LastWriteTime = (Get-Date).AddMinutes(-20)
Ok ((Run $r) -eq 3) '11d held (<1 h idle)'
# 11-DR1 (owner 2026-12-04): the DEFAULT no longer holds on a mere touch - the same idle draft parks
$env:GIT_AUTOSYNC_LIVE_OWNER = ''; $env:GIT_AUTOSYNC_OWNER_CHECK = $own
$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; (Get-Item "$($r.a)\x.txt").LastWriteTime = (Get-Date).AddHours(-2)
Ok ((Run $r) -eq 0) '11-DR1 a merely-touched idle draft parks by default'
Ok ((git -C $r.a rev-parse HEAD) -eq (git -C $r.a rev-parse origin/main)) '11-DR1 moved to origin by default'
$env:GIT_AUTOSYNC_OWNER_CHECK = 'off'; $env:GIT_AUTOSYNC_LIVE_OWNER = ''

# 12 the status snapshot drops keys for repos no longer in the list on a FULL pass, but a single-repo run
#    keeps the rest of the table (2026-11-19: a phantom repo "a" rendered as a live verdict for weeks, and
#    the map only ever grew). The array MUST be passed via -Command: `pwsh -File s.ps1 -Repo a,b`
#    stringifies it and binds the extra element positionally (see the git-autosync repo memory).
$status = Join-Path $root 'git-autosync-status.json'
Remove-Item $status -ErrorAction SilentlyContinue
$g1 = Join-Path $root 'ghost1'; $g2 = Join-Path $root 'ghost2'
foreach ($d in $g1, $g2) { & pwsh -NoProfile -Command "New-Item -ItemType Directory -Force '$d' | Out-Null; git init -q -b main '$d' | Out-Null" *> $null }
& pwsh -NoProfile -Command "& '$tool' -Repo @('$g1','$g2')" *> $null
$keys = @((Get-Content $status -Raw | ConvertFrom-Json).PSObject.Properties.Name)
Ok (($keys -contains 'ghost1') -and ($keys -contains 'ghost2')) '12 full pass wrote both keys'
$j = Get-Content $status -Raw | ConvertFrom-Json
$j | Add-Member -NotePropertyName 'ghostX' -NotePropertyValue @{ at = [DateTime]::UtcNow.ToString('o'); code = 0; msg = 'in sync' } -Force
[IO.File]::WriteAllText($status, ($j | ConvertTo-Json -Depth 5))
& pwsh -NoProfile -Command "& '$tool' -Repo @('$g1','$g2')" *> $null
$keys = @((Get-Content $status -Raw | ConvertFrom-Json).PSObject.Properties.Name)
Ok (-not ($keys -contains 'ghostX')) '12 full pass dropped the ghost key'
Ok (($keys -contains 'ghost1') -and ($keys -contains 'ghost2')) '12 real keys kept'
& pwsh -NoProfile -Command "& '$tool' -Repo '$g1'" *> $null
$keys = @((Get-Content $status -Raw | ConvertFrom-Json).PSObject.Properties.Name)
Ok ($keys -contains 'ghost2') '12 single-repo run kept the other keys'

# 13 -Doctor must never crash and must print a verdict (exit 0 ok/warn, 3 problem - both accepted, the
#    task may legitimately not be installed on the machine running the suite); -Explain is read-only.
$r = Fresh; Push-B $r 'x.txt' "d`n"
# -File, NOT -Command "& '<script>'": a script that calls `exit 3` reaches the caller as exit code 1 through
# the -Command wrapper (measured 2026-11-28 on pwsh 7: same script, -File -> 3, -Command -> 1, while an
# `exit 0` script gives 0 both ways). So this assertion used to be unfalsifiable for the one verdict it
# exists to accept: on a machine where the doctor legitimately reports FAIL - the hosted runner, which has no
# scheduled task - the code arrived as 1 and the suite was red on main with nothing wrong with the tool.
$doc = (& pwsh -NoProfile -File $tool -Repo $r.a -Doctor 2>&1 | Out-String); $docRc = $LASTEXITCODE
Ok ($docRc -in @(0, 3)) '13 -Doctor exits 0 or 3' "rc=$docRc; tail: $(($doc -split "`n" | Where-Object { $_ } | Select-Object -Last 3) -join ' | ')"
Ok ($doc -match 'DOCTOR:') '13 -Doctor prints a verdict line'
# 13g MUTATION on the guard itself: a crash inside the report path must still come out as a verdict.
#     The copy below is the real tool with the one line that computes the report forced to throw. Without
#     the try/catch in git-autosync.ps1 this exits 1 with no DOCTOR line - which is what the hosted runner
#     reported; with it, the failure is REPORTED (exit 3) instead of being a mystery exit code.
$crashCopy = Join-Path $root 'doctor-crash.ps1'
$srcText = Get-Content -LiteralPath $tool -Raw
$forced = $srcText -replace [regex]::Escape('try { $d = Invoke-AutosyncDoctor }'), "try { throw 'forced doctor failure' }"
if ($forced -ceq $srcText) {
  Ok $false '13g a doctor crash is reported, not a crash code' 'the copy could not be mutated (the line that computes the report changed) - this control would be vacuous'
} else {
  [IO.File]::WriteAllText($crashCopy, $forced)
  $crashDoc = (& pwsh -NoProfile -File $crashCopy -Repo $r.a -Doctor 2>&1 | Out-String); $crashRc = $LASTEXITCODE
  $crashWhy = "rc=$crashRc; tail: $(($crashDoc -split "`n" | Where-Object { $_ } | Select-Object -Last 3) -join ' | ')"
  Ok (($crashRc -in @(0, 3)) -and ($crashDoc -match 'DOCTOR:') -and ($crashDoc -match 'forced doctor failure')) '13g a crash inside the report becomes a verdict, never a crash code' $crashWhy
}
$hBefore = (git -C $r.a rev-parse HEAD)
$ex = (& pwsh -NoProfile -Command "& '$tool' -Explain '$($r.a)'" 2>&1 | Out-String)
Ok ($ex -match 'explain .*(read-only)') '13 -Explain prints its banner'
Ok ((git -C $r.a rev-parse HEAD) -eq $hBefore) '13 -Explain moved nothing'
# 13b stale dirty work: a dirty file idle > threshold is WARNed by -Doctor (drift 2026-11-20), a fresh one is not
$r = Fresh; W "$($r.a)\y.txt" "fresh`n"
$doc = (& pwsh -NoProfile -Command "& '$tool' -Repo '$($r.a)' -Doctor" 2>&1 | Out-String)
Ok ($doc -match 'OK   no dirty path idle') '13b fresh dirty edit is not stale'
W "$($r.a)\old.txt" "old`n"; Age "$($r.a)\old.txt"   # 10 h old
$env:GIT_AUTOSYNC_STALE_DIRTY_HOURS = '6'
$doc = (& pwsh -NoProfile -Command "& '$tool' -Repo '$($r.a)' -Doctor" 2>&1 | Out-String)
$st = (& pwsh -NoProfile -Command "& '$tool' -Repo '$($r.a)' -Status" 2>&1 | Out-String)
Remove-Item Env:GIT_AUTOSYNC_STALE_DIRTY_HOURS
Ok ($doc -match 'WARN .*1 dirty path\(s\) idle > 6h .*old\.txt') '13b idle untracked file is WARNed by name'
Ok ($doc -notmatch 'y\.txt\)') '13b the fresh edit is not named'
Ok ($st -match 'uncommitted work idle > 6h' -and $st -match '1 path\(s\), oldest \d+h: old\.txt') '13b -Status lists the idle work'
Ok ((Get-Content "$($r.a)\old.txt" -Raw) -eq "old`n") '13b stale check touched nothing'
# 13c ISOLATION: the stale-work ask that -Doctor just sent goes to THIS suite's coord root, never to the live journal.
#     Before the fix the spawned agentq read only AGENTQ_HOME, so every run of this suite asked repo:<fixture> in the
#     real ~/.codai/coord journal under the caller's session (10 such asks in 20,000 journal lines, 2026-12-24/25).
$leaf13 = Split-Path $r.a -Leaf
$aqInstalled = Join-Path $HOME '.copilot\bin\agentq.ps1'
if (Test-Path -LiteralPath $aqInstalled) {
  $fj13 = Join-Path $env:GIT_AUTOSYNC_COORD 'journal.jsonl'
  $mine13 = @(if (Test-Path -LiteralPath $fj13) { Get-Content -LiteralPath $fj13 | Where-Object { $_ -match '"event":"ask"' -and $_ -match [regex]::Escape("repo:$leaf13") } })
  $liveJ13 = Join-Path $HOME '.codai\coord\journal.jsonl'
  $live13 = @(if (Test-Path -LiteralPath $liveJ13) { Get-Content -LiteralPath $liveJ13 -Tail 5000 | Where-Object { $_ -match [regex]::Escape("repo:$leaf13") } })
  Ok ($live13.Count -eq 0) '13c the stale-work ask never reaches the live journal' "$($live13.Count) line(s) of $liveJ13 name repo:$leaf13"
  Ok ($mine13.Count -ge 1) '13c the stale-work ask lands in the suite''s own coord journal' "$fj13 has $($mine13.Count) ask line(s) for repo:$leaf13"
} else { "SKIP 13c no installed agentq at $aqInstalled, so -Doctor sends no ask" }

# 14 -VerifyBackups: EVERY refs/backup/* ref must resolve to a readable commit; batched, exit 3 otherwise
$r = Fresh
$head = git -C $r.a rev-parse HEAD
git -C $r.a update-ref refs/backup/ok $head
$blob = ('hello' | git -C $r.a hash-object -w --stdin)          # a ref to a BLOB is not a readable commit
git -C $r.a update-ref refs/backup/notacommit $blob
$vb = (& pwsh -NoProfile -File $tool -Repo $r.a -VerifyBackups 2>&1 | Out-String); $vrc = $LASTEXITCODE
Ok ($vrc -eq 3) '14 exits 3 when a backup ref is unreadable'
Ok ($vb -match '1/2 refs readable') '14 reports readable/total'
Ok ($vb -match 'UNREADABLE refs/backup/notacommit') '14 names the unreadable ref'
git -C $r.a update-ref -d refs/backup/notacommit
$vb2 = (& pwsh -NoProfile -File $tool -Repo $r.a -VerifyBackups 2>&1 | Out-String); $vrc2 = $LASTEXITCODE
Ok ($vrc2 -eq 0) '14 exits 0 when every backup ref is readable'
Ok ($vb2 -match '1/1 refs readable') '14 all readable'
Ok ($vb2 -notmatch 'UNREADABLE') '14 no unreadable ref named'
# -Json: one object { at, exit, unreadable, repos:[{repo,readable,total,unreadable}] }
$vj = ((& pwsh -NoProfile -File $tool -Repo $r.a -VerifyBackups -Json 2>$null | Out-String).Trim()) | ConvertFrom-Json
Ok ($vj.exit -eq 0 -and @($vj.repos).Count -eq 1 -and $vj.repos[0].total -eq 1 -and $vj.repos[0].readable -eq 1 -and $vj.unreadable -eq 0) '14 -Json: all readable, exit 0'
git -C $r.a update-ref refs/backup/notacommit $blob
$vjb = ((& pwsh -NoProfile -File $tool -Repo $r.a -VerifyBackups -Json 2>$null | Out-String).Trim()) | ConvertFrom-Json
Ok ($vjb.exit -eq 3 -and $vjb.unreadable -eq 1 -and (@($vjb.repos[0].unreadable) -contains 'refs/backup/notacommit')) '14 -Json: names the unreadable ref, exit 3'
git -C $r.a update-ref -d refs/backup/notacommit

# 15 -Doctor -Json: ONE JSON line (the frozen daemon record) + a journal line on a verdict CHANGE only
$jf = Join-Path $env:GIT_AUTOSYNC_COORD 'journal.jsonl'
Remove-Item $env:GIT_AUTOSYNC_STATE -ErrorAction SilentlyContinue   # no stored verdict -> the next run is a change
Remove-Item $jf -ErrorAction SilentlyContinue
$r = Fresh; Push-B $r 'x.txt' "j`n"
$jout = (& pwsh -NoProfile -File $tool -Repo $r.a -Doctor -Json 2>$null | Out-String); $jrc = $LASTEXITCODE
$jout = $jout.Trim()
$rec = $null; try { $rec = $jout | ConvertFrom-Json } catch { }
Ok ($null -ne $rec) '15 -Json stdout parses as one JSON object'
Ok ($jout -notmatch '(?m)^(OK|FAIL|WARN|INFO|DOCTOR)') '15 -Json stdout carries no human lines'
Ok (($rec.PSObject.Properties.Name -join ',') -eq 'name,at,verdict,okCount,warnCount,failCount,lines,failStreak,history') '15 record has the frozen keys'
Ok ($rec.name -eq 'git-autosync') '15 record name is git-autosync'
Ok ($rec.verdict -in @('ok', 'warn', 'fail')) '15 verdict is one of ok|warn|fail'
Ok ($rec.failCount -eq @($rec.lines | Where-Object { "$_" -match '^FAIL' }).Count) '15 failCount matches the FAIL lines'
Ok ($jrc -eq $(if ($rec.failCount -gt 0) { 3 } else { 0 })) '15 exit code matches the verdict'
Ok ($rec.failStreak -eq 0 -and @($rec.history).Count -eq 0) '15 no prior history on a first run'
Ok (Test-Path $jf) '15 journal line written on the first change'
$n1 = @(Get-Content $jf).Count
Ok ($n1 -ge 1 -and (Get-Content $jf -Raw) -match 'daemon-doctor') '15 journal line is event daemon-doctor'
$null = & pwsh -NoProfile -File $tool -Repo $r.a -Doctor -Json 2>$null
$n2 = @(Get-Content $jf).Count
Ok ($n1 -eq $n2) '15 no journal line while the verdict is unchanged'
# 15b the change detector on RECOVERY: seed a fresh status snapshot so the 'no snapshot' FAIL clears; the
#     journal must gain exactly one line iff the verdict actually changed (machine-independent).
$statusFile = Join-Path (Split-Path $env:GIT_AUTOSYNC_STATE -Parent) 'git-autosync-status.json'
[IO.File]::WriteAllText($statusFile, (@{ (Split-Path $r.a -Leaf) = @{ at = [DateTime]::UtcNow.ToString('o'); code = 0; msg = 'in sync' } } | ConvertTo-Json -Depth 4))
$rec2 = ((& pwsh -NoProfile -File $tool -Repo $r.a -Doctor -Json 2>$null | Out-String).Trim()) | ConvertFrom-Json
$n3 = @(Get-Content $jf).Count
if ($rec2.verdict -ne $rec.verdict) { Ok ($n3 -eq $n2 + 1) "15b recovery ($($rec.verdict)->$($rec2.verdict)) writes exactly one line" }
else { Ok ($n3 -eq $n2) '15b unchanged verdict writes no line' }
Ok (((Get-Content $env:GIT_AUTOSYNC_STATE -Raw | ConvertFrom-Json).lastDoctorVerdict) -eq $rec2.verdict) '15b stored verdict tracks the latest'

# 16 LONG REFUSE: a refusal open for >30 min must alert - a journal event + a loud block at the top of
#    the pass output - at most once per 30 min per repo, keeping the FIRST-seen time, clearing on
#    recovery, and re-alerting on a fresh refusal (codai 2026-11-22: ~4 h of silent "refuse: unpushed
#    commit ... conflicts with origin/main" that alerted nobody). Never touches the real ~/.codai/coord.
#    Isolation: its OWN coord root and its own pass mutex. A pass returns exit 3 for `skip:` (another
#    pass holds the mutex) and for `error:` too, so sharing the suite's coord/mutex with the earlier
#    sections - or with the real machine-wide daemon, which holds this mutex for minutes at a time -
#    could make a case pass the exit-code check while nothing was recorded.
$prevCoord = $env:GIT_AUTOSYNC_COORD; $prevMutex = $env:GIT_AUTOSYNC_MUTEX
$env:GIT_AUTOSYNC_COORD = Join-Path $root 'coord16'
$env:GIT_AUTOSYNC_MUTEX = 'Local\gas16-' + [guid]::NewGuid().ToString('N')
$rf = Join-Path $env:GIT_AUTOSYNC_COORD 'autosync-state.json'
$jr = Join-Path $env:GIT_AUTOSYNC_COORD 'journal.jsonl'
function RefuseState { if (Test-Path $rf) { Get-Content $rf -Raw | ConvertFrom-Json -AsHashtable } else { @{} } }
function SinceOf([string]$leaf) { $s = RefuseState; if ($s -and $s.ContainsKey($leaf) -and $s[$leaf]) { "$($s[$leaf]['since'])" } else { '' } }
function ReasonOf([string]$leaf) { $s = RefuseState; if ($s -and $s.ContainsKey($leaf) -and $s[$leaf]) { "$($s[$leaf]['reason'])" } else { '' } }
function AgeSince([string]$leaf, [int]$minutes) {
  $s = RefuseState
  if (-not $s -or -not $s.ContainsKey($leaf)) { return $false }
  $s[$leaf]['since'] = ([DateTime]::UtcNow.AddMinutes(-$minutes)).ToString('o')
  [IO.File]::WriteAllText($rf, ($s | ConvertTo-Json -Depth 6))
  return $true
}
function LrJournal([string]$leaf) { @(Get-Content $jr -ErrorAction SilentlyContinue | Where-Object { $_ -match 'git-autosync-long-refuse' -and $_ -match [regex]::Escape($leaf) }).Count }
function RunOut($r) { & pwsh -NoProfile -File $tool -Repo $r.a -ReplayRepos '*' 2>&1 | Out-String }

$r = Fresh; Push-B $r 'x.txt' "theirs`n"; W "$($r.a)\x.txt" "ours`n"; $leaf = Split-Path $r.a -Leaf
# 16a first refuse stamps `since` + records the reason
$o16 = RunOut $r; $rc16 = $LASTEXITCODE
Ok (($rc16 -eq 3) -and ($o16 -match 'refuse:')) "16a refused: $($o16.Trim())"
Ok ((SinceOf $leaf) -and (ReasonOf $leaf) -like 'refuse*') '16a first refuse stamps since + reason'
# 16b a refuse (aged to) 5 min old keeps the ORIGINAL since and does not alert yet
Ok (AgeSince $leaf 5) '16b aged the recorded refusal'
$five = SinceOf $leaf
$out = RunOut $r
Ok ((SinceOf $leaf) -eq $five) '16b keeps the ORIGINAL since on a later pass'
Ok ($out -notmatch 'LONG REFUSE') '16b no alert before 30 min'
# 16c 31 min after `since` -> alerts exactly once (loud block + one journal event + the next step)
[void](AgeSince $leaf 31)
$out = RunOut $r
Ok ($out -match '== LONG REFUSE \(>30 min\) ==') '16c loud block header printed'
Ok (($out -match [regex]::Escape($leaf)) -and ($out -match 'refusing for \d+m')) '16c block names the repo + duration'
Ok (($out -match 'agentq status -All') -and ($out -match 'agentq publish')) '16c block carries the next step'
Ok ((LrJournal $leaf) -eq 1) '16c journaled exactly once'
# 16d still 31 min after `since`, but seconds after the alert -> inside the 30-min window, no second alert
$out = RunOut $r
Ok ($out -notmatch 'LONG REFUSE') '16d no duplicate alert inside the notify window'
Ok ((LrJournal $leaf) -eq 1) '16d still exactly one journal event'
# 16e recovery (the local file now equals upstream, so the clone can move) clears the entry
W "$($r.a)\x.txt" "theirs`n"
Ok ((Run $r) -eq 0) '16e recovered'
Ok (-not (RefuseState).ContainsKey($leaf)) '16e entry cleared on recovery'
# 16f a fresh refusal after recovery stamps a NEW since and alerts again once it ages past 30 min
#    A refusal needs an INCOMING change to collide with, so push a new upstream commit to x.txt first -
#    without it the clone is simply in sync and nothing is recorded.
Push-B $r 'x.txt' "theirs3`n"
W "$($r.a)\x.txt" "ours2`n"
$o16f = RunOut $r
Ok (($LASTEXITCODE -eq 3) -and ($o16f -match 'refuse:')) "16f refused again: $($o16f.Trim())"
$fresh = SinceOf $leaf
Ok ($fresh -and $fresh -ne $five) '16f fresh since differs from the old one'
[void](AgeSince $leaf 31)
$out = RunOut $r
Ok ($out -match '== LONG REFUSE \(>30 min\) ==') '16f alerts again after recovery'
Ok ((LrJournal $leaf) -eq 2) '16f a second journal event'
$env:GIT_AUTOSYNC_COORD = $prevCoord; $env:GIT_AUTOSYNC_MUTEX = $prevMutex

Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
