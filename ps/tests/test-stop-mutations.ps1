<#
.SYNOPSIS
  Mutation test for the Stop-hook suite: prove the tests would actually fail.

.DESCRIPTION
  A green suite is not evidence. The previous Stop hook had a passing test file
  for months while blocking 23% of the endings it was written to catch, because
  every case was invented to match a pattern that already existed.

  This breaks the classifier in specific ways and asserts the suite goes red.
  If a mutation survives, that behaviour is untested.
#>
$ErrorActionPreference = 'Stop'

# SANDBOX. Mutations run on a COPY of the hook + classifier + suite in %TEMP%.
# Mutating the live files in place left the registered Stop hook mutated THREE
# times (2026-09-25 twice, 2026-09-26: `-and $false -and` silently disabled the
# open-todo enforcement) whenever a run was interrupted -- the backup-restore
# in `finally` never runs when the process is killed. Every file resolves its
# siblings via $PSScriptRoot, so a copied tree is a faithful harness.
$live = $PSScriptRoot
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ("stop-mutations-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
# A hard-killed run leaves its sandbox behind (the cleanup at the end never
# runs), and 15 of them had accumulated by 2026-11-24. Sweep the leftovers on
# the way in, excluding the one just created and anything still in use.
Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'stop-mutations-*' -EA SilentlyContinue |
    Where-Object { $_.FullName -ne $sandbox -and $_.LastWriteTime -lt (Get-Date).AddMinutes(-30) } |
    Remove-Item -Recurse -Force -EA SilentlyContinue
New-Item -ItemType Directory -Force (Join-Path $sandbox 'lib') | Out-Null
Copy-Item (Join-Path $live 'lib\StopClassifier.psm1') (Join-Path $sandbox 'lib\StopClassifier.psm1')
Copy-Item (Join-Path $live 'no-permission-stop.ps1') $sandbox
Copy-Item (Join-Path $live 'test-no-permission-stop.ps1') $sandbox
$liveHashes = @{}
foreach ($f in 'lib\StopClassifier.psm1', 'no-permission-stop.ps1') { $liveHashes[$f] = (Get-FileHash (Join-Path $live $f)).Hash }

# The hook keeps its disk-backed runaway counter in ~/.codai/stop-state. This
# harness used to DELETE that live directory between cases, so a run wiped the
# state of sessions that were asserting on it -- the suite then failed for a
# reason that had nothing to do with the mutation (measured 2026-11-24: 2 of 6
# identical runs red). Point the hook and the suite at a private directory.
$stateDir = Join-Path $sandbox 'state'
New-Item -ItemType Directory -Force $stateDir | Out-Null
$prevStateDir = $env:CODAI_STOP_STATE_DIR
$env:CODAI_STOP_STATE_DIR = $stateDir

$lib = Join-Path $sandbox 'lib\StopClassifier.psm1'
$suite = Join-Path $sandbox 'test-no-permission-stop.ps1'
$orig = Get-Content $lib -Raw

# Keep a real backup on disk. An earlier version relied only on the in-memory
# string and left the file mutated (TailChars stuck at 50) when a run was
# interrupted -- a test harness that can corrupt the thing it tests is worse
# than no harness. The backup is restored unconditionally at the end.
$backup = "$lib.mutation-backup"
Copy-Item $lib $backup -Force
$origHash = (Get-FileHash $lib).Hash

function Restore-Lib {
    Copy-Item $backup $lib -Force
    if ((Get-FileHash $lib).Hash -ne $origHash) { throw "restore produced a different file!" }
}

$mutations = @(
    @{ Name = 'remove all Ask patterns';   Do = { param($s) $s -replace '(?s)\$script:Asks = @\(.*?\n\)', '$script:Asks = @()' } }
    @{ Name = 'remove all SoftStop rules'; Do = { param($s) $s -replace '(?s)\$script:SoftStops = @\(.*?\n\)', '$script:SoftStops = @()' } }
    @{ Name = 'remove Legitimate exempts'; Do = { param($s) $s -replace '(?s)\$script:Legitimate = @\(.*?\n\)', '$script:Legitimate = @()' } }
    @{ Name = 'remove WaitStops';          Do = { param($s) $s -replace '(?s)\$script:WaitStops = @\(.*?\n\)', '$script:WaitStops = @()' } }
    @{ Name = 'remove WaitPendingWork';    Do = { param($s) $s -replace '(?s)\$script:WaitPendingWork = @\(.*?\n\)', '$script:WaitPendingWork = @()' } }
    @{ Name = 'job handle always present'; Do = { param($s) $s -replace "\$script:JobHandle = '[^']+'", "`$script:JobHandle = '.'" } }
    @{ Name = 'job handle never present';  Do = { param($s) $s -replace "\$script:JobHandle = '[^']+'", "`$script:JobHandle = '(?!)'" } }
    @{ Name = 'open todos ignored in wait'; Do = { param($s) $s -replace 'if \(\$OpenTodoCount -gt 0\)', 'if ($false)' } }
    @{ Name = 'wait stops treated as legit'; Do = { param($s) $s -replace "Block = \`$true; Kind = 'wait'", "Block = `$false; Kind = 'legit-wait'" } }
    # 2026-11-29 refactor (StopClassifier.psm1:414): the old early `if ($UsedAskQuestions) { return $none }`
    # is gone; the flag now feeds `$asked`, consumed at :429. Neutralising the assignment is the same
    # guarantee: an ending that asked AND still names work must not pass.
    @{ Name = 'ignore askQuestions flag';  Do = { param($s) $s -replace '(?m)^\s*\$asked = .*$', '    $asked = $false' } }
    @{ Name = 'never block (always none)'; Do = { param($s) $s -replace '(?m)^\s*\$tail = .*$', '    return $none' } }
    # 2026-11-29 refactor (:401-407): the handoff gate is no longer a `-and` on one condition; it is its
    # own block. Disabling THAT block is the equivalent mutation (killing the dead branch, not the file).
    @{ Name = 'handoff check removed';     Do = { param($s) $s -replace 'if \(\$handoffTail -match \$script:HandoffMention\) \{', 'if ($false) {' } }
    @{ Name = 'handoff prompt not required'; Do = { param($s) $s -replace "\$script:HandoffPrompt = '[^']+'", "`$script:HandoffPrompt = '.'" } }
    @{ Name = 'tail window shrunk to 50';  Do = { param($s) $s -replace '\[int\]\$TailChars = 1600', '[int]$TailChars = 50' } }
    # 2026-11-29: the handoff branch must consult the SAME outstanding-work signal
    # as the rest of the file. Narrowing that signal back to the announcement-only
    # list IS the regression the user reported (their "Ce ramane deschis" +
    # new-chat ending was allowed), so it is a first-class mutant.
    # NOTE: it narrows the SIGNAL, not the branch -- mutating `if ($outstanding)` to
    # `if ($stillWorking)` is NOT killable, because the heading cue "Ce ramane
    # deschis" is matched by BOTH lists, so the two spellings agree on that case.
    # The discriminating case is the one whose cue lives ONLY in SoftStops
    # ('a Recommendations heading + a new-chat sentence' below).
    @{ Name = 'outstanding signal narrowed to StillWorking'; Do = { param($s) $s -replace '(?s)\$outstanding = \$stillWorking -or.*?\$OpenTodoCount -gt 0', '$outstanding = $stillWorking' } }
    # ... and the diacritic fold is load-bearing: the Romanian patterns are written
    # in plain ASCII, so without the fold an accented ending is invisible to them.
    @{ Name = 'diacritic fold removed';    Do = { param($s) $s -replace '(?s)function ConvertTo-AsciiFold \{.*?\n\}', "function ConvertTo-AsciiFold { param([string]`$Text) return `$Text }" } }
    # 2026-11-29: an exhausted context is allowed only with a handoff note. Making
    # the cue invisible is the same as dropping that requirement.
    @{ Name = 'context limit not recognised'; Do = { param($s) $s -replace "(?m)^\`$script:ContextLimit = '.*'", "`$script:ContextLimit = '(?!)'" } }
    # 2026-11-29 round 2, from the 7-day miss report: three shapes that survived every
    # list. Each is neutralised by rewriting its own alternation to something impossible,
    # and each has a dedicated case below, so a survivor would be a red suite.
    @{ Name = 'reflexive announcement cue removed'; Do = { param($s) $s -replace 'se \(landeaz\|public\|repar\|testeaz\|verific\|aplic\|scri\|adaug\|activeaz\|rul\|proceseaz\)', 'se (zzz)' } }
    @{ Name = 'results-will-resume-me cue removed'; Do = { param($s) $s -replace '\(results\|they\|it\|the jobs\?\) will \(resume\|wake\|come back to\|get back to\) me', '(zzz) will (resume) me' } }
    @{ Name = 'tracker-pointer cue removed'; Do = { param($s) $s -replace '\(urm[^)]*rirea\|tracker-ul\|trackerul\)', '(zzz)' } }
    # 2026-11-30 (user): an ending that sends him to a new chat must ship the prompt or
    # claim completion. Neutralising the cue, or ignoring the closure half, reopens it.
    @{ Name = 'new-chat cue requirement removed'; Do = { param($s) $s -replace "(?s)\`$script:NewChatCue = @\(.*?\n\)", "`$script:NewChatCue = @()" } }
    @{ Name = 'prompt-as-path not recognised'; Do = { param($s) $s -replace "(?m)^\`$script:PromptAsPath = '.*'", "`$script:PromptAsPath = '(?!)'" } }
    @{ Name = 'new-scope framing ignored (closure phrasing blocks)'; Do = { param($s) $s -replace "(?m)^\`$script:NewScopeFraming = '.*'", "`$script:NewScopeFraming = '(?!)'" } }
    # 2026-11-30: the earlier mutant here ("closure ignored in the handoff branch") became
    # OBSOLETE -- closure was deliberately removed from the prompt path (a closure claim
    # must not exempt an ending that sends the REMAINDER to another chat). An inapplicable
    # -replace is a no-op, and a no-op mutant reports a false SURVIVED. This is the mutant
    # that pins the new direction: re-introducing the closure exemption must go red on the
    # real Vitals ending, which claims completion and still hands the rest to a new chat.
    @{ Name = 'closure suppresses the new-chat rule (round-11 regression)'; Do = { param($s) $s -replace '-not \$hasPrompt -and \(\$isNewChatCue', '-not $hasPrompt -and -not $closure -and ($isNewChatCue' } }
    # 2026-12-02: the fix that made "Goal **complete**." -- the user's own ending -- fire the
    # repo-tracker fact. Reverting either half must turn the suite red, or the fix is decorative.
    @{ Name = 'markdown emphasis defeats the closure claim (bold regression)'; Do = { param($s) $s -replace '(?m)^\s*\$tailNoEmph = .*$', '    $tailNoEmph = $tail' } }
    @{ Name = 'bare done-word no longer a closure claim'; Do = { param($s) $s -replace '(?m)^\$script:DoneLexicon = .*$', "`$script:DoneLexicon = '(?!)'" } }
    # 2026-12-05: the research-loop vocabulary added after the user screenshotted four endings that
    # were ALLOWED. Each mutator removes one cue; the dedicated cases above ('loop: next problem in
    # the loop', 'loop: the loop continues from here') then have no other pattern to fire on, so a
    # survivor would be a red suite.
    @{ Name = 'research-loop: next-problem nomination removed'; Do = { param($s) $s.Replace('(target|problem|row|item|case|entry|task)', '(zzz)') } }
    @{ Name = 'research-loop: loop-continues cue removed'; Do = { param($s) $s.Replace('(continues|goes on|keeps going|stays (armed|open)|remains (armed|open)|is (still )?(armed|resumable|open|going|in progress))', '(zzz)') } }
    # 2026-11-30: the defect that killed the LIVE hook for every session. PowerShell has
    # NO trailing comma, so a ',' before a list's ')' makes the module unparseable and
    # Import-Module throws. The suite's parse guard (top of test-no-permission-stop.ps1)
    # is what kills this mutant -- before the guard existed the whole class was invisible
    # to this harness, and the file reached the installed hook by a direct edit.
    # 2026-12-05: retargeted. The old anchor was the 'the rest' element, which the loop
    # fix made the LAST element WITH a comma (so the mutant's search no longer matched and
    # it reported BROKEN). Point it at the current last element of $script:StillWorking.
    @{ Name = 'dangling comma before a list close (syntax error)'; Do = { param($s) $s.Replace("rand|problema)\b'`n", "rand|problema)\b',`n") } }
    # 2026-12-05 closing contract.
    @{ Name = 'status line never required after real work'; Do = { param($s) $s -replace '\$requireStatus = \(\$ToolCallCount -ge \$StatusMinToolCalls\)', '$requireStatus = $false' } }
    @{ Name = 'DONE accepted without a prompt decision'; Do = { param($s) $s.Replace('if (-not $noPrompt) {', 'if ($false) {') } }
    @{ Name = 'no-prompt claim not held against open work'; Do = { param($s) $s.Replace('if ($openNamed) {', 'if ($false) {') } }
    @{ Name = 'BLOCKED accepted without a reason'; Do = { param($s) $s.Replace('if ($rest.Length -ge 15 -or', 'if ($true -or') } }
    # 2026-12-19 (owner decision): act on the askQuestions answer, and the reason text renders as written.
    @{ Name = 'DONE after an answered askQuestions accepted'; Do = { param($s) $s.Replace('Block = $true; Kind = ''act''; Pattern = ''status: done after', 'Block = $false; Kind = ''done''; Pattern = ''status: done after') } }
    @{ Name = 'no-status ending after an answered askQuestions reads as status'; Do = { param($s) $s.Replace('Block = $true; Kind = ''act''; Pattern = "no status line after an answered', 'Block = $true; Kind = ''status''; Pattern = "no status line after an answered') } }
    @{ Name = 'unknown status value reported as a missing line'; Do = { param($s) $s.Replace('if ($looseStatus.Count -gt 0) {', 'if ($false) {') } }
    @{ Name = 'IN CURS no longer read as in progress'; Do = { param($s) $s.Replace('|in lucru|in curs)', '|in lucru)') } }
    @{ Name = 'Stadiu no longer read as a status label'; Do = { param($s) $s.Replace('(?:status|stare|stadiu)[*_ \t]*[:\-][*_` \t]*(done', '(?:status|stare)[*_ \t]*[:\-][*_` \t]*(done') } }
    @{ Name = 'reason fence inside a double-quoted string (renders as a TAB)'; Do = { param($s) $s.Replace('''  Status: HANDOFF - <why this cannot continue here> followed by the fenced ```text prompt.''', '"  Status: HANDOFF - <why this cannot continue here> followed by the fenced ```text prompt."') } }
)

# The hook script itself carries the freeze-critical logic: the disk-backed
# runaway guard (stop_hook_active is ALWAYS false in VS Code, measured 188/0)
# and the todo enforcement. Both were added after a real freeze, so both must
# be covered or the same failure returns unnoticed.
$hookFile = Join-Path $sandbox 'no-permission-stop.ps1'
$hookOrig = Get-Content $hookFile -Raw
$hookBackup = "$hookFile.mutation-backup"
Copy-Item $hookFile $hookBackup -Force
$hookHash = (Get-FileHash $hookFile).Hash

$hookMutations = @(
    @{ Name = 'runaway guard disabled (blocks forever)'
        Do  = { param($s) $s -replace '\$MaxConsecutiveBlocks = 3', '$MaxConsecutiveBlocks = 9999' } }
    @{ Name = 'runaway yield re-arms instantly (sawtooth)'
        Do  = { param($s) $s -replace 'Set-BlockStreak \$MaxConsecutiveBlocks', 'Set-BlockStreak 0' } }
    @{ Name = 'open todos ignored'
        Do  = { param($s) $s -replace '\$openTodos\.Count -gt 0', '$false' } }
    @{ Name = 'open todo count not passed to classifier'
        Do  = { param($s) $s -replace '-OpenTodoCount \$openTodos\.Count', '' } }
    # 2026-11-30: the hook must FAIL OPEN when the classifier cannot load. Mutating the
    # sentinel's own exit code is the equivalent of losing the try/catch: the hook then
    # errors on every turn instead of allowing it, and the suite's "a broken classifier
    # fails OPEN and leaves a marker" case goes red (Invoke-Hook throws on a non-zero
    # exit, which that case catches and reports as a failure).
    @{ Name = 'classifier load failure fails CLOSED (every turn errors)'
        Do  = { param($s) $s -replace '(?m)^(\s*# FAIL-OPEN SENTINEL[^\r\n]*\r?\n)(\s*)exit 0', ('${1}${2}exit 1') } }
    # 2026-12-19: the transcript facts behind kind 'act'.
    @{ Name = 'answered-ask flag not passed to the classifier'
        Do  = { param($s) $s.Replace(' -AskAnsweredIdle:$askAnsweredIdle', '') } }
    @{ Name = 'a dismissed askQuestions counts as answered'
        Do  = { param($s) $s.Replace('if ($l.data.success -eq $false) { $askLast = -1 }', 'if ($false) { $askLast = -1 }') } }
    @{ Name = 'a tool started after the answer is ignored'
        Do  = { param($s) $s.Replace('Select-Object -Skip ($askLast + 1) | Where-Object { $_.type -eq ''tool.execution_start'' }', 'Where-Object { $false }') } }
)

# ONE loop over both files. An earlier version ran the hook mutations first
# and then reset $survived = @(), silently discarding their results -- a
# harness bug of exactly the kind this harness exists to catch.
$survived = @()
$all = @()
foreach ($m in $mutations)     { $all += @{ M = $m; File = $lib;      Orig = $orig;     Backup = $backup;     Hash = $origHash } }
foreach ($m in $hookMutations) { $all += @{ M = $m; File = $hookFile; Orig = $hookOrig; Backup = $hookBackup; Hash = $hookHash } }

foreach ($item in $all) {
    $m = $item.M
    $mutated = & $m.Do $item.Orig
    if ($mutated -eq $item.Orig) {
        # The pattern no longer matches the source, so this mutation tested
        # NOTHING while still printing a line. That is how a harness quietly
        # stops covering the code it claims to cover -- treat it as broken.
        Write-Host "  BROKEN $($m.Name) -- pattern no longer matches the source; update the mutation" -ForegroundColor Red
        $survived += "$($m.Name) (no-op: harness out of date)"
        continue
    }
    Set-Content $item.File -Value $mutated -Encoding utf8 -NoNewline
    try {
        # The suite exercises the disk-backed runaway guard, so stale state
        # from the previous mutation run would change the outcome.
        Remove-Item $stateDir -Recurse -Force -EA SilentlyContinue
        & pwsh -NoProfile -ExecutionPolicy Bypass -File $suite -Quiet *> $null
        $code = $LASTEXITCODE
    }
    finally {
        Copy-Item $item.Backup $item.File -Force
        if ((Get-FileHash $item.File).Hash -ne $item.Hash) { throw "restore of $($item.File) produced a different file!" }
    }
    if ($code -ne 0) { Write-Host "  KILLED $($m.Name)" -ForegroundColor DarkGreen }
    else { Write-Host "  SURVIVED $($m.Name)" -ForegroundColor Red; $survived += $m.Name }
}

# Restore-and-verify: the suite must be green again.
Restore-Lib
Remove-Item $stateDir -Recurse -Force -EA SilentlyContinue
& pwsh -NoProfile -ExecutionPolicy Bypass -File $suite -Quiet *> $null
if ($LASTEXITCODE -ne 0) {
    Write-Host "`nRESTORE FAILED - suite is red with the original file!" -ForegroundColor Red
    exit 1
}
Remove-Item $backup -Force -EA SilentlyContinue
Remove-Item $hookBackup -Force -EA SilentlyContinue
$env:CODAI_STOP_STATE_DIR = $prevStateDir
Remove-Item $sandbox -Recurse -Force -EA SilentlyContinue
foreach ($f in $liveHashes.Keys) {
    if ((Get-FileHash (Join-Path $live $f)).Hash -ne $liveHashes[$f]) {
        Write-Host "LIVE FILE CHANGED DURING RUN: $f" -ForegroundColor Red
        exit 1
    }
}

Write-Host ""
if ($survived.Count) {
    Write-Host "SURVIVED: $($survived -join ', ')" -ForegroundColor Red
    exit 1
}
Write-Host "All $($all.Count) mutations killed. Suite is not decorative." -ForegroundColor Green
