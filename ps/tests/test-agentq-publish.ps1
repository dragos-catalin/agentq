# Behavioural tests for `agentq publish` (ADR 0003 W1-2): commit -Paths onto the CURRENT origin tip in a
# throwaway index, never touching the caller's index/worktree; revert guard; topic verify; -Land.
# Isolated: AGENTQ_HOME, CODAI_WT_ROOT and AGENTQ_CONFIG point into %TEMP%; a bare repo = origin.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqpub-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'
$env:AGENTQ_SESSION = 'test-pub'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"minFreeCommitGB":0}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function W([string]$f, [string]$t) { [IO.File]::WriteAllText($f, $t) }
# A setup push whose result is thrown away (`git push -q origin main 2>$null`) turns a failed push into a
# WRONG verdict several lines later. Measured 2026-12-20 in a land gate (pool of 4): case 10 reported
# `nothing to publish - origin/main already has these 1 path(s) as on disk` for the -Force delete, which is
# what publish correctly answers when g.txt never reached origin/main; the same suite was 43/0 alone twice.
# PushMain keeps git's own output, retries ONCE and says so on an INFO line, and throws when both attempts
# fail - a broken setup is then reported as a broken setup, never as a publish regression.
function PushMain([string]$what) {
  $out = ''; $c = 0
  foreach ($try in 1, 2) {
    $out = (@(& git -C $repo push -q origin main 2>&1 | ForEach-Object { "$_" }) -join ' | '); $c = $LASTEXITCODE
    if ($c -eq 0) { return }
    Write-Host "INFO ${what}: git push origin main failed (attempt $try, exit $c): $out"
    Start-Sleep -Seconds 2
  }
  throw "${what}: git push origin main failed twice (exit $c): $out"
}

$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'; $other = Join-Path $tmp 'other'
git init -q --bare -b main $bare
git init -q -b main $repo
W "$repo\a.txt" "a1`na2`na3`n"; W "$repo\b.txt" "b`n"; W "$repo\keep.txt" "k`n"
git -C $repo add -A; git -C $repo commit -qm init
git -C $repo remote add origin $bare; git -C $repo push -q -u origin main 2>$null
git clone -q $bare $other 2>$null
Push-Location $repo
try {
  # 1 basic: edit a.txt; someone else lands b.txt meanwhile; publish puts ONLY a.txt on top of the new tip
  W "$other\b.txt" "b2`n"; git -C $other commit -qam 'other b'; git -C $other push -q origin main 2>$null
  W "$repo\a.txt" "a1`na2-mine`na3`n"
  W "$repo\keep.txt" "dirty-not-published`n"
  git -C $repo add keep.txt
  $idxBefore = (Get-FileHash (Join-Path $repo '.git\index')).Hash
  $o = AQ publish -Paths a.txt -Message 'feat: mine' -Purpose 'test basic' -Onto main
  Check '1 exit 0' ($code -eq 0) $o
  $topic = ([regex]::Match($o, 'pushed origin/(\S+) =')).Groups[1].Value
  Check '1 topic pushed' ([bool]$topic) $o
  git -C $repo fetch -q origin
  $tsha = "$(git -C $repo rev-parse "origin/$topic" 2>$null)".Trim()
  Check '1 parent = current tip (has other b)' ($tsha -and ((git -C $repo show "$($tsha):b.txt") -join '') -eq 'b2')
  Check '1 a.txt = mine' ($tsha -and ((git -C $repo show "$($tsha):a.txt") -join "`n") -match 'a2-mine')
  Check '1 keep.txt not published' ($tsha -and ((git -C $repo show "$($tsha):keep.txt") -join '') -eq 'k')
  Check '1 caller index untouched' ((Get-FileHash (Join-Path $repo '.git\index')).Hash -eq $idxBefore)
  Check '1 caller HEAD untouched' ((git -C $repo rev-parse HEAD) -ne $tsha)
  Check '1 trailers' ($tsha -and ((git -C $repo log -1 --format=%B $tsha) -join "`n") -match 'Agent-Purpose: test basic')
  git -C $repo reset -q -- keep.txt

  # 2 revert guard: origin changed a.txt after my base (added a line); my disk copy lacks it -> refused (exit 5)
  git -C $other pull -q 2>$null; W "$other\a.txt" "a0-landed`na1`na2`na3`n"; git -C $other commit -qam 'land a0'; git -C $other push -q origin main 2>$null
  W "$repo\a.txt" "a1`na2-again`na3`n"
  $o = AQ publish -Paths a.txt -Message 'feat: again' -Purpose 'test guard' -Onto main
  Check '2 refused exit 5' ($code -eq 5) $o
  Check '2 reason names the file' ($o -match 'a\.txt') $o
  $o = AQ publish -Paths a.txt -Message 'feat: again' -Purpose 'test guard force' -Onto main -Force -NoPush
  Check '2 -Force overrides' ($code -eq 0 -and $o -match 'publish: [0-9a-f]{12}') $o

  # 3 nothing to publish: disk == tip for the path
  git -C $repo fetch -q origin; W "$repo\b.txt" "b2`n"
  $o = AQ publish -Paths b.txt -Message 'chore: noop' -Purpose 'test noop' -Onto main
  Check '3 nothing to publish' ($code -eq 0 -and $o -match 'nothing to publish') $o

  # 4 an INTENDED deletion needs -Force (case 10 proves the refusal without it); with -Force the old
  #   delete semantics are kept.
  git -C $repo checkout -q -f -B main origin/main 2>$null
  Remove-Item "$repo\keep.txt"
  $o = AQ publish -Paths keep.txt -Message 'chore: rm keep' -Purpose 'test delete' -Onto main -NoPush -Force
  Check '4 delete exit 0' ($code -eq 0) $o
  $sha4 = ([regex]::Match($o, 'publish: ([0-9a-f]{12})')).Groups[1].Value
  Check '4 keep.txt gone in commit' ([bool]$sha4 -and -not (git -C $repo rev-parse --verify -q "$($sha4):keep.txt" 2>$null))
  git -C $repo checkout -q -- keep.txt 2>$null

  # 5 CRLF on disk with .gitattributes text=auto -> stored LF (same blob a normal commit would store).
  # TWO attempts with DISTINCT content (2026-12-17). Measured in a land gate on a saturated box (the pool
  # ran 4 suites beside ~600 processes): this check reported red (`blob != expect`) while the same suite is
  # 43/0 alone, three times in a row (`.copilot-tmp/lands/publish-suite-x3.txt`). The comparison is two git
  # READS - the published blob vs `hash-object --path` - and a starved box can fail or empty either read;
  # that is a measurement of the BOX, not a verdict about publish. The retry re-publishes and re-reads BOTH
  # blobs, so it cannot fake a real eol/filter regression: that fails both rounds and the check stays red.
  # The detail keeps BOTH rounds; run-all.ps1 glues the multi-line value onto the FAIL line.
  W "$repo\.gitattributes" "* text=auto`n"; git -C $repo add .gitattributes; git -C $repo commit -qm attrs; git -C $repo push -q origin main 2>$null
  $ok5 = $false; $detail5 = ''
  for ($a5 = 1; $a5 -le 2 -and -not $ok5; $a5++) {
    W "$repo\c.txt" "x$a5`r`ny$a5`r`n"
    $o = AQ publish -Paths c.txt -Message "feat: c$a5" -Purpose "test eol $a5" -Onto main -NoPush
    $sha5 = ([regex]::Match($o, 'publish: ([0-9a-f]{12})')).Groups[1].Value
    $blob = if ($sha5) { "$(git -C $repo rev-parse "$($sha5):c.txt")".Trim() } else { '' }
    $expect = "$(git -C $repo hash-object --path c.txt c.txt)".Trim()
    $ok5 = ($code -eq 0 -and $sha5 -and $blob -eq $expect)
    $detail5 = "$detail5[$a5] $o blob=$blob expect=$expect "
  }
  Check '5 blob == what git add would store' $ok5 $detail5

  # 6 -Land: publishes and lands onto origin/main, topic deleted afterwards
  git -C $repo fetch -q origin; git -C $repo checkout -q -f -B main origin/main 2>$null
  W "$repo\d.txt" "d`n"
  $o = AQ publish -Paths d.txt -Message 'feat: d' -Purpose 'test land' -Onto main -Land
  git -C $repo fetch -q --prune origin
  Check '6 landed' ($code -eq 0 -and ((git -C $repo show origin/main:d.txt) -join '') -eq 'd') $o
  Check '6 publish topic removed' (@(git -C $repo for-each-ref --format='%(refname)' 'refs/remotes/origin/publish/').Count -eq 1) ((git -C $repo for-each-ref --format='%(refname)' 'refs/remotes/origin/publish/') -join ',')

  # 8 land: a pre-push hook that fails ONCE on an infra pattern is retried and lands (W2-3);
  #   a real failure (AssertionError) is not retried
  $hooks = Join-Path $bare 'hooks'
  $flagF = Join-Path $tmp 'flaked.flag'
  $hook = "#!/bin/sh`nread o n r; [ `"`$r`" = refs/heads/main ] || exit 0`nif [ ! -f '$($flagF -replace '\\','/')' ]; then touch '$($flagF -replace '\\','/')'; echo 'Error: Failed to start forks worker for test files'; exit 1; fi`nexit 0`n"
  [IO.File]::WriteAllText((Join-Path $hooks 'pre-receive'), $hook)
  git -C $repo fetch -q origin; git -C $repo checkout -q -f -B main origin/main 2>$null
  W "$repo\e.txt" "e`n"
  $o = AQ publish -Paths e.txt -Message 'feat: e' -Purpose 'test flake' -Onto main -Land
  git -C $repo fetch -q origin
  Check '8 infra flake retried and landed' ($code -eq 0 -and ((git -C $repo show origin/main:e.txt) -join '') -eq 'e') $o
  [IO.File]::WriteAllText((Join-Path $hooks 'pre-receive'), "#!/bin/sh`nread o n r; [ `"`$r`" = refs/heads/main ] || exit 0`necho 'AssertionError: expected 1 to be 2'; echo 'Failed to start forks worker'; exit 1`n")
  W "$repo\f.txt" "f`n"
  $o = AQ publish -Paths f.txt -Message 'feat: f' -Purpose 'test real fail' -Onto main -Land
  Check '8 real failure not retried (exit 7)' ($code -eq 7) $o
  Remove-Item (Join-Path $hooks 'pre-receive')
  $j8 = Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Raw
  Check '8 flake journaled once' (([regex]::Matches($j8, '"event":"flake"')).Count -eq 1)

  # 7 journal has publish + publish-refused
  # 9 batched publish: 150 new files + a path with spaces + a non-ASCII path + a delete + an exec-bit file,
  #   all in ONE publish; content, modes and deletion must be exact, and it must not scale per path.
  git -C $repo fetch -q origin; git -C $repo checkout -q -f -B main origin/main 2>$null
  New-Item -ItemType Directory -Force "$repo\many", "$repo\sp ace" | Out-Null
  W "$repo\x.sh" "#!/bin/sh`n"; git -C $repo add x.sh; git -C $repo update-index --chmod=+x x.sh
  git -C $repo commit -qm 'exec'; git -C $repo push -q origin main 2>$null
  $many = 1..150 | ForEach-Object { "many/f$_.txt" }
  foreach ($m in $many) { W "$repo\$m" "$m`n" }
  W "$repo\sp ace\a b.txt" "spaced`n"
  W "$repo\many\ăîșț.txt" "diacritice`n"
  W "$repo\x.sh" "#!/bin/sh`necho 2`n"
  Remove-Item "$repo\d.txt"
  $plist9 = @($many) + @('sp ace/a b.txt', 'many/ăîșț.txt', 'x.sh', 'd.txt')
  $sw = [Diagnostics.Stopwatch]::StartNew()
  # -Force: d.txt is an intended deletion (see case 10 for what happens without it)
  $o = AQ publish -Paths ($plist9 -join ',') -Message 'feat: many' -Purpose 'test batch' -Onto main -NoPush -Force
  $sw.Stop()
  $sha9 = ([regex]::Match($o, 'publish: ([0-9a-f]{12})')).Groups[1].Value
  Check '9 exit 0' ($code -eq 0 -and [bool]$sha9) $o
  $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
  $names9 = if ($sha9) { @(git -C $repo -c core.quotepath=off ls-tree -r --name-only $sha9) } else { @() }
  [Console]::OutputEncoding = $prevEnc
  Write-Host "INFO 9 publish of $($plist9.Count) paths took $([int]$sw.Elapsed.TotalSeconds) s"
  Check '9 all 150 files present' (@($many | Where-Object { $names9 -contains $_ }).Count -eq 150)
  Check '9 file content exact' ($sha9 -and ((git -C $repo show "$($sha9):many/f77.txt") -join '') -eq 'many/f77.txt')
  Check '9 path with spaces' ($names9 -contains 'sp ace/a b.txt')
  Check '9 non-ASCII path' ($names9 -contains 'many/ăîșț.txt') (($names9 | Where-Object { $_ -match 'diac|many/[^f]' }) -join ',')
  Check '9 deletion applied' ($names9 -notcontains 'd.txt')
  $mode9 = if ($sha9) { ("$(git -C $repo ls-tree $sha9 -- x.sh)" -split '\s+')[0] } else { '' }
  Check '9 exec bit kept' ($mode9 -eq '100755') $mode9
  # Measured 2026-10-28 on a loaded box: per-path code 3638 s, batched 134 s (incl. fetch + process start).
  Check '9 154 paths batched, not per path (< 600 s; per-path code took 3638 s)' ($sw.Elapsed.TotalSeconds -lt 600) "$([int]$sw.Elapsed.TotalSeconds) s"

  # 10 THE BUG (data loss 2026-11-26): -Paths names the files to publish. A listed path that is GONE
  #    from disk must be refused (exit 4) - never silently turned into an index deletion that drops
  #    the file from the target branch while printing PUBLISH_EXIT=0.
  git -C $repo fetch -q origin; git -C $repo checkout -q -f -B main origin/main 2>$null
  W "$repo\g.txt" "g`n"; git -C $repo add g.txt; git -C $repo commit -qm g
  PushMain 'case 10 setup (g.txt)'
  git -C $repo fetch -q origin
  # The case is only meaningful when origin/main HAS g.txt: otherwise "delete g.txt" equals the tip tree.
  if (-not "$(git -C $repo rev-parse --verify -q 'origin/main:g.txt' 2>$null)".Trim()) { throw "case 10 setup: origin/main has no g.txt after commit + push + fetch (local HEAD $(git -C $repo rev-parse --short HEAD), origin/main $(git -C $repo rev-parse --short origin/main))" }
  Remove-Item "$repo\g.txt" -Force -ErrorAction SilentlyContinue
  if (Test-Path "$repo\g.txt") { throw "case 10 setup: g.txt is still on disk, the drop under test did not happen" }
  $mainBefore = "$(git -C $repo rev-parse origin/main)".Trim()
  $o = AQ publish -Paths 'g.txt' -Message 'chore: drop g' -Purpose 'test silent delete refused' -Onto main
  Check '10 refused exit 4' ($code -eq 4) $o
  Check '10 reason names g.txt' ($o -match 'g\.txt') $o
  Check '10 says DELETE' ($o -match 'DELETE') $o
  Check '10 nothing pushed' ("$(git -C $repo rev-parse origin/main)".Trim() -eq $mainBefore) $o
  $o = AQ publish -Paths 'g.txt' -Message 'chore: drop g' -Purpose 'test delete with force' -Onto main -NoPush -Force
  Check '10 -Force deletes (commit created)' ($code -eq 0 -and $o -match 'publish: [0-9a-f]{12}') $o

  # 11 FORMAT (PUBLISHFORMAT20261130): publish runs the repo's own formatter over the listed paths before
  #    hashing, so an unformatted file can no longer reach CI. There is no real prettier in the temp repo, so
  #    a stub appends a marker to every file it is handed; the published blob must carry it. Three assertions
  #    keep it non-vacuous: the marker appears WITH the step, is ABSENT with the opt-out, and a non-formattable
  #    extension (.ps1) is never handed to the formatter.
  git -C $repo fetch -q origin; git -C $repo checkout -q -f -B main origin/main 2>$null
  New-Item -ItemType Directory -Force "$repo\node_modules\.bin" | Out-Null
  W "$repo\.prettierrc" "{ }`n"
  [IO.File]::WriteAllText("$repo\node_modules\.bin\prettier.cmd", "@echo off`r`nfor %%F in (%*) do ( if exist ""%%~F"" echo // fmt>>""%%~F"" )`r`nexit /b 0`r`n")
  W "$repo\m1.mjs" "const a=1`n"
  W "$repo\p1.ps1" "`$a=1`n"
  $o = AQ publish -Paths 'm1.mjs,p1.ps1' -Message 'feat: fmt' -Purpose 'test format' -Onto main -NoPush
  $sha11 = ([regex]::Match($o, 'publish: ([0-9a-f]{12})')).Groups[1].Value
  Check '11 exit 0' ($code -eq 0 -and [bool]$sha11) $o
  Check '11 .mjs formatted (marker committed)' ($sha11 -and ((git -C $repo show "$($sha11):m1.mjs") -join "`n") -match '// fmt') $o
  Check '11 .ps1 NOT handed to prettier' ($sha11 -and -not (((git -C $repo show "$($sha11):p1.ps1") -join "`n") -match '// fmt'))
  Check '11 publish-format journaled' ((Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Raw) -match '"event":"publish-format"')
  W "$repo\m2.mjs" "const b=2`n"
  $env:AGENTQ_PUBLISH_NO_FORMAT = '1'
  $o = AQ publish -Paths 'm2.mjs' -Message 'feat: nofmt' -Purpose 'test format optout' -Onto main -NoPush
  Remove-Item Env:AGENTQ_PUBLISH_NO_FORMAT -ErrorAction SilentlyContinue
  $sha11b = ([regex]::Match($o, 'publish: ([0-9a-f]{12})')).Groups[1].Value
  Check '11 opt-out publishes unformatted' ($code -eq 0 -and $sha11b -and -not (((git -C $repo show "$($sha11b):m2.mjs") -join "`n") -match '// fmt'))

  # 12 append-only guard: an `*.ledger.jsonl` may never lose a record the tip already has, even when the
  #    caller's worktree copy is stale relative to the tip AND base == tip. That combination is exactly
  #    what made the older revert guard blind: it compares only the lines ADDED between -Base and the tip,
  #    so with the default base (taken at publish time) a dropped pre-existing record is invisible.
  #    MEASURED 2026-12-15: a tracker note landed on main and was deleted TWICE by later sibling publishes
  #    whose worktree ledger predated it, while the ledger's line count stayed equal (a line replaced).
  $led = Join-Path $repo 'docs\notes.ledger.jsonl'
  New-Item -ItemType Directory -Force (Split-Path $led) | Out-Null
  W $led "{`"k`":`"L1`"}`n{`"k`":`"L2`"}`n{`"k`":`"L3`"}`n"
  git -C $repo add 'docs/notes.ledger.jsonl' 2>$null
  git -C $repo commit -qm 'ledger L1-L3' 2>$null
  git -C $repo push -q origin main 2>$null
  git -C $repo fetch -q origin 2>$null
  # the stale copy: drop L3 ON DISK without committing, so base(HEAD) == tip and the older guard stays quiet
  W $led "{`"k`":`"L1`"}`n{`"k`":`"L2`"}`n"
  $o = AQ publish -Paths 'docs/notes.ledger.jsonl' -Message 'chore: ledger' -Purpose 'test append-only guard' -Onto main
  Check '12 stale ledger refused exit 6' ($code -eq 6) $o
  Check '12 the refusal names the lost record' ($o -match 'L3' -and $o -match 'LOSE records') $o
  # the normal path must still work: a correctly APPENDED copy publishes fine
  W $led "{`"k`":`"L1`"}`n{`"k`":`"L2`"}`n{`"k`":`"L3`"}`n{`"k`":`"L4`"}`n"
  $o = AQ publish -Paths 'docs/notes.ledger.jsonl' -Message 'chore: ledger append' -Purpose 'test append-only ok' -Onto main -NoPush
  Check '12 an APPENDED ledger publishes fine' ($code -eq 0 -and $o -match 'publish: [0-9a-f]{12}') $o

  # 7 journal has publish + publish-refused
  $j = Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -Raw
  Check '7 journal publish' ($j -match '"event":"publish"')
  Check '7 journal publish-refused' ($j -match '"event":"publish-refused"')
} finally { Pop-Location; Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
if ($fail) { "FAILED $fail"; exit 1 } else { 'ALL OK'; exit 0 }
