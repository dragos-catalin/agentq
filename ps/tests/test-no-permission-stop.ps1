<#
.SYNOPSIS
  Tests for the Stop-hook classifier.

.DESCRIPTION
  Two layers, because the first alone was decorative for months:

  1. Unit cases over StopClassifier.psm1 -- every case is taken VERBATIM from a
     real transcript ending, not invented. Cases marked BLOCK were followed by
     the user typing a bare "continua"; cases marked PASS were followed by the
     user moving on to new work.

  2. An end-to-end case through the actual hook process, proving it emits the
     single JSON object VS Code needs, and honours stop_hook_active.

  Run: pwsh -NoProfile -File test-no-permission-stop.ps1
#>
[CmdletBinding()]
param([switch]$Quiet, [string]$HookRoot)

# 2026-11-30: Windows PowerShell 5.1 -- the shell VS Code runs hooks with -- leaves
# $PSScriptRoot / $PSCommandPath EMPTY while evaluating a param DEFAULT in a script that
# also declares [CmdletBinding()]. A plain reference binds '' silently (the hook then does
# nothing and says nothing) and a cmdlet call in the default throws at BIND time, so the
# script dies before its first line. Measured live: this hook stopped starting its audit,
# and test-no-permission-stop.ps1 could not run under 5.1 at all. Resolved in the BODY.
if (-not $HookRoot) { $HookRoot = $PSScriptRoot }
$ErrorActionPreference = 'Stop'

# PARSE the module BEFORE importing it (2026-11-30).
# LIVE INCIDENT: a dangling comma -- PowerShell has NO trailing comma in an array
# literal, so a ',' before the list's ')' is a syntax error -- made
# lib\StopClassifier.psm1 unparseable, and because the file had been edited in place
# the installed Stop hook threw "ParserError: Missing expression after ','" on EVERY
# turn of EVERY session. Import-Module would surface that as a raw parser error from
# inside a module load; this check names the file, the line, the column and the
# message, and it runs BEFORE the import so the verdict is readable. It is also what
# kills the 'dangling comma' mutant in test-stop-mutations.ps1.
$classifierPath = Join-Path $HookRoot 'lib\StopClassifier.psm1'
$parseTokens = $null; $parseErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($classifierPath, [ref]$parseTokens, [ref]$parseErrors)
if (@($parseErrors).Count -gt 0) {
    Write-Host "`nFAIL  $classifierPath does not parse - the Stop hook cannot load:" -ForegroundColor Red
    foreach ($pe in @($parseErrors)) {
        Write-Host ("      L{0}C{1}: {2}" -f $pe.Extent.StartLineNumber, $pe.Extent.StartColumnNumber, $pe.Message) -ForegroundColor DarkRed
    }
    Write-Host "      (PowerShell has NO trailing comma in an array literal: a ',' before ')' is a syntax error.)" -ForegroundColor DarkRed
    exit 1
}

Import-Module $classifierPath -Force
$hook = Join-Path $HookRoot 'no-permission-stop.ps1'

# Sandbox the hook's block-streak state for the whole run.
#
# Measured 2026-11-24: two consecutive runs of this same file, unchanged code,
# gave different verdicts -- run A PASS 96 FAIL 0, run B FAIL 'open todos block
# a clean-looking ending'. The hook keeps a per-session block counter in
# $HOME\.codai\stop-state (its "yield after 3 blocks" guard), and the cases that
# expect a block inherited a streak left by the runaway-guard case in the
# previous run, so they yielded instead. The hook exposes CODAI_STOP_STATE_DIR
# for exactly this; the suite was still writing to the LIVE directory and
# selectively deleting a few files, which is why the coin flip survived.
# A flaky suite is worse than a missing one: it teaches the reader to ignore red.
$script:PreviousStopStateDir = $env:CODAI_STOP_STATE_DIR
$env:CODAI_STOP_STATE_DIR = Join-Path ([IO.Path]::GetTempPath()) "codai-stop-state-test-$PID"
New-Item -ItemType Directory -Force -Path $env:CODAI_STOP_STATE_DIR | Out-Null

# 2026-12-04: a LIVE armed research-continue latch makes the REAL hook block every
# "should not block" case (measured: the owner arms it for the research loop, and this
# suite then went 143/19 for a reason that had nothing to do with the classifier).
# Point it at a fresh, absent temp path so the suite is immune to what the owner armed.
$script:PreviousResearchLatch = $env:CODAI_RESEARCH_LATCH
$env:CODAI_RESEARCH_LATCH = Join-Path ([IO.Path]::GetTempPath()) "codai-research-latch-test-$PID.json"
if (Test-Path $env:CODAI_RESEARCH_LATCH) { Remove-Item $env:CODAI_RESEARCH_LATCH -Force -ErrorAction SilentlyContinue }

$script:Pass = 0; $script:Fail = 0
# Evidence from the last hook invocation, so a failure line can distinguish
# "wrong verdict" from "machine was busy" (see Invoke-Hook).
$script:LastHookMs = 0
$script:LastHookTimedOut = $false
function Assert-Case {
    param([string]$Name, [string]$Text, [bool]$ShouldBlock, [switch]$UsedAsk, [int]$OpenTodos = 0, [string]$Kind, [string]$RepoRoot = '', [int]$ToolCalls = -1, [switch]$AskIdle)
    $v = Test-TurnEndsBadly -Text $Text -UsedAskQuestions:$UsedAsk -OpenTodoCount $OpenTodos -RepoRoot $RepoRoot -ToolCallCount $ToolCalls -AskAnsweredIdle:$AskIdle
    if ($v.Block -eq $ShouldBlock -and (-not $Kind -or $v.Kind -eq $Kind)) {
        $script:Pass++
        if (-not $Quiet) { Write-Host "  PASS  $Name" -ForegroundColor DarkGreen }
    }
    else {
        $script:Fail++
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        Write-Host "        expected Block=$ShouldBlock$(if ($Kind) { " [$Kind]" }) got $($v.Block) [$($v.Kind)] $($v.Pattern)" -ForegroundColor DarkRed
    }
}

Write-Host "`n== should BLOCK: prose permission-asking ==" -ForegroundColor Cyan
Assert-Case 'EN want-me-to' 'Fixed the parser and all tests pass. Want me to apply the same change to the other two adapters?' $true
Assert-Case 'EN let-me-know' 'Refactored the module. Let me know which of the three options you prefer.' $true
Assert-Case 'RO vrei-sa' 'Am reparat validarea si testele trec. Vrei sa continui cu restul modulelor?' $true
Assert-Case 'RO astept-aprobarea' 'Migrarea e scrisa si verificata local. Ele asteapta aprobarea ta.' $true
Assert-Case 'RO decizia-ta' 'Anularea a sapte randuri critice e decizia ta.' $true
Assert-Case 'RO cand-decizi' 'Acum functioneaza, deci REVOKE poate merge mai departe cand decizi.' $true
Assert-Case 'RO imi-spui' 'Mic, critic, singurul unde un RCE da tot. Imi spui si il fac.' $true

Write-Host "`n== should BLOCK: soft stops naming outstanding work ==" -ForegroundColor Cyan
Assert-Case 'AXIOM announced nine writers' 'Baseline is verified (typecheck all packages RC=0, guards green except the two error codes their owners raise in this wave). Dispatching wave 1 — nine writers, disjoint file sets, one block.' $true
Assert-Case 'AXIOM now I dispatch' 'Baseline is green. Now I dispatch wave one: nine writers, disjoint file sets, all in the leased worktree.' $true
Assert-Case 'completed dispatch is a report' 'Dispatched nine writers; all completed and all tests pass.' $false
Assert-Case 'EN screenshot writing server half' 'I have all the patterns. Writing the server half now (lane B) — starting with the service.' $true
Assert-Case 'EN screenshot subagents unavailable independent work' "Subagents are upstream-blocked, so I'm implementing both lanes myself. Writing the server half now." $true
Assert-Case 'EN completed implementation report' 'I implemented both lanes and verified the service.' $false
Assert-Case 'EN testing passed report' 'Testing passed.' $false
Assert-Case 'EN writing complete report' 'Writing is complete.' $false
Assert-Case 'EN action in progress is unfinished' "I'm implementing both lanes myself." $true


Assert-Case 'RO ce-urmeaza heading' "Toate testele trec.`n`n## Ce urmeaza`n`nSC-0044 si-a crescut importanta." $true
Assert-Case 'RO ce-urmeaza with qualifier' "Gata.`n`nCe urmeaza, in ordinea valorii:`n`n1. P1-0119 - critic" $true
Assert-Case 'RO urmeaza bold' "Commit facut.`n`n**Urmeaza**`n`nrestul modulelor" $true
Assert-Case 'RO ramane heading' "Am comis totul.`n`n## Ramane, tot cu aprobare`n`n- SC-0076 critic" $true
Assert-Case 'EN next-step-would-be' 'Shipped the endpoint. A next step would be wiring the SDK.' $true
Assert-Case 'RO recomand-ca-urmatorul' 'Typecheck curat pe fisierele mele. Recomand 1 ca urmatorul - e singurul care corupe o declaratie.' $true
Assert-Case 'RO urmatorul-pas' 'Nu mai e evident stricat. **Urmatorul pas:** portarea celor sase comportamente ramase.' $true
Assert-Case 'EN stubbed-out' 'Wired the route. The connector is stubbed out for now until the API is confirmed.' $true
Assert-Case 'RO de-implementat' 'Schema e gata. Ramane de implementat sweep-ul de retentie.' $true
Assert-Case 'EN numbered backlog' "Done.`n`n1. **Index missing** - the feed filters on an unindexed column`n2. **Retention** - no sweep exists yet" $true
Assert-Case 'EN not-committed' 'All three fixes are in the working tree. Nothing is committed yet.' $true
Assert-Case 'RO urmatorul-colon' 'Memory updated + session note. Următorul: **R4** - ce s-a schimbat per snapshot.' $true
Assert-Case 'EN next-colon midline' 'Tracker: **24 done, 3 wontfix, 11 open**. Next: **EP-013** (preference centre) finishes P3.' $true
Assert-Case 'EN let-me-implement tail' 'Now I have enough. Let me implement, starting with **O** (capability model + render guard).' $true
Assert-Case 'EN Next.js is not Next:' 'Next.js 16 upgrade is complete and verified.' $false
# Policy 2026-10-12: a background job is not a pause. These two used to be
# legitimate stops; the first names follow-up work, the second names no job.
Assert-Case 'EN wait-notification + then verify' 'Still building. I will end the turn here and act on the completion notification - then verify the live revision.' $true -Kind wait
Assert-Case 'EN background pickup, no handle' 'The deploys are still running in the background. I will pick this up when they finish.' $true -Kind wait
Assert-Case 'EN local-only' 'Migration 0545 is applied locally only; staging and production are untouched.' $true

# Taken verbatim from a screenshot the user sent: the turn ends with a
# "## Recommendations" heading and a ranked list of work the agent could have
# simply done. A recommendation that the agent is able to execute is not a
# recommendation, it is deferred work.
Assert-Case 'EN Recommendations heading' @'
Also caught in my own work: the sweeps guard hard-coded 13 of 23 schedulers. Both fixed before commit.

## Recommendations

1. **SC-0086 first** - it is small, and it is also the natural first WIF consumer.
2. **SC-0081 still blocks the production KMS flip** and remains the largest open issue.
3. **Confirm brivio-prod-app / brivio-dev-app keys are unused** - if so, the two oldest keys vanish.

Unchanged caveats: all commits used the fast path, so the full RUN_HOOKS=1 gate has not run.
'@ $true

# The heading ALONE, with no numbered list. The case above passed only because
# of the numbered-backlog rule -- "## Recommendations" itself was invisible,
# while the Romanian "## Recomandari" was already caught. Asymmetry like that
# is exactly what a measured suite is for.
Assert-Case 'EN Recommendations heading, prose body' @'
All 214 tests pass and typecheck is clean.

## Recommendations

Use a dedicated service account for the worker instead of the default compute SA.
'@ $true
Assert-Case 'RO Recomandari heading' "Totul comis, testele trec.`n`n## Recomandari`n`nFoloseste un SA dedicat pentru worker." $true

Write-Host "`n== handoff: prompt required ONLY when work remains (user 2026-11-29) ==" -ForegroundColor Cyan
# A closure with nothing outstanding is now CORRECT without a prompt: the user
# asked (2026-11-29) that the next-chat prompt NOT be pushed when the agent
# judges the goal complete and says anything new belongs in a fresh chat.
Assert-Case 'EN closure without prompt is allowed' 'Goal is done and deployed. The handoff is in /memories/repo/handoffs/x.md. Any new work can start in a fresh chat.' $false
# But a handoff that still parks work is blocked, prompt or not.
Assert-Case 'RO chat nou fara prompt (restul ramane)' 'Totul e comis si verificat. Pentru restul, deschide un chat nou.' $true
Assert-Case 'handoff + askQuestions + work left' 'Decision taken. Updated the handoff note; continue in a new chat.' $true -UsedAsk

Write-Host "`n== repo tracker: a done-claim in a repo with open rows is blocked (2026-12-01) ==" -ForegroundColor Cyan
# The user's own words: "chiar daca n-au acelasi scop, daca mai sunt trackere ramase in repo,
# sa imi ofere promptul corect". The tracker read must fire ONLY when the ending CLAIMS
# closure (a 10.9 MB index is never read on an ordinary turn) and must be SKIPPED for a
# repo with nothing open. CODAI_TRACKER_INDEX points the module at a fixture.
$trkDir = Join-Path $env:CODAI_STOP_STATE_DIR 'repo-tracker'
$trkRepo = Join-Path $trkDir 'codai'
New-Item -ItemType Directory -Force -Path $trkRepo | Out-Null
$trkIndex = Join-Path $trkDir 'index.json'
$prevTrkIndex = $env:CODAI_TRACKER_INDEX
function Write-TrkFixture([int]$Todo) {
    $idx = [pscustomobject]@{
        version = 1; generatedAt = '2026-12-01T00:00:00Z'
        repos = @([pscustomobject]@{
            repo = 'codai'; root = $trkRepo; git = $null; rootIssue = $null
            trackers = @([pscustomobject]@{ id = 'K2'; file = 'plan/k2.csv'; countsByStatus = [pscustomobject]@{ done = 10; todo = $Todo } })
            drift = $null
        })
    }
    [IO.File]::WriteAllText($trkIndex, ($idx | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
}
$env:CODAI_TRACKER_INDEX = $trkIndex
$doneClaim = 'Obiectivul e incheiat si verificat pe fiecare punct bifat.'
Write-TrkFixture -Todo 4
# THE regression guard: remove the tracker read from the classifier and this FAILS.
Assert-Case 'done-claim, repo has open rows' $doneClaim $true -Kind closure -RepoRoot $trkRepo
$trkV = Test-TurnEndsBadly -Text $doneClaim -RepoRoot $trkRepo
$trkReason = Get-StopBlockReason -Kind $trkV.Kind
if ($trkReason -match 'REPO TRACKER' -and $trkReason -match 'K2') { $script:Pass++ }
else { $script:Fail++; Write-Host 'FAIL the block reason must NAME the repo tracker (REPO TRACKER + K2)' -ForegroundColor Red }
# An ending that claims nothing must NOT consult the repo tracker at all.
$trkV2 = Test-TurnEndsBadly -Text 'Am terminat implementarea; toate testele trec.' -RepoRoot $trkRepo
if (-not $trkV2.Block) { $script:Pass++ }
else { $script:Fail++; Write-Host "FAIL a non-closure ending must ignore the repo tracker (got $($trkV2.Kind))" -ForegroundColor Red }
# A repo with nothing open is not a reason to block, even under a done-claim.
Write-TrkFixture -Todo 0
Assert-Case 'done-claim, repo all closed' $doneClaim $false -RepoRoot $trkRepo
# No RepoRoot (the pre-change call shape) keeps the old behaviour.
Assert-Case 'done-claim, no repo root passed' $doneClaim $false
# 2026-12-02: markdown emphasis and a bare "Done." must not defeat the claim. The user's
# own ending was "Goal **complete**." -- the literal "goal (is )?(done|complete)" did not
# match through the bold, so the tracker fact was never consulted and no prompt was ever
# required. Both shapes are pinned here so the fix cannot silently revert.
Write-TrkFixture -Todo 4
Assert-Case 'done-claim with markdown emphasis + repo open rows' 'Goal **complete**. Other trackers remain open (codai-frontier-launch 161).' $true -Kind closure -RepoRoot $trkRepo
Assert-Case 'bare Done + repo open rows' 'Done. Other trackers remain open (codai-frontier-launch 161, codai-student-frontier 96).' $true -Kind closure -RepoRoot $trkRepo
Assert-Case 'bold Gata + repo open rows' '**Gata.** Alte trackere raman deschise.' $true -Kind closure -RepoRoot $trkRepo
Write-TrkFixture -Todo 0
Assert-Case 'emphasis claim, repo all closed -> not blocked' 'Goal **complete** and verified on every point.' $false -RepoRoot $trkRepo
if ($prevTrkIndex) { $env:CODAI_TRACKER_INDEX = $prevTrkIndex } else { Remove-Item Env:CODAI_TRACKER_INDEX -ErrorAction SilentlyContinue }


Write-Host "`n== prompt camouflage: a fenced next-chat prompt must not hide work (2026-11-29) ==" -ForegroundColor Cyan
# Measured 2026-11-29 over 14 h of transcripts: 79 endings were followed by a
# user "Continua"; in each the closing message ended with a fenced prompt, and
# that fence hid the announcement before it. These three lock the fix.
Assert-Case 'fenced prompt after an announcement' @'
Now let me implement the remaining three items.

```text
Goal: finish it.
```
'@ $true -Kind 'soft'
Assert-Case 'askQuestions then announces work' 'Decisions raised. Let me read both writers.' $true -Kind 'soft' -UsedAsk
Assert-Case 'handoff with prompt but work remains' @'
Wrote the handoff note. Next: port the six screens.

```text
Goal: port the screens.
```
'@ $true -Kind 'handoff'

Write-Host "`n== handoff CAMOUFLAGE: every outstanding-work list must be consulted (2026-11-29) ==" -ForegroundColor Cyan
# The user's own case (Vitals session eb662712, verbatim): a tidy report whose
# last third is a "Ce ramane deschis" list, then a sentence handing the rest to
# a new chat. It was ALLOWED and the user had to type "continua" -- because the
# handoff branch asked ONLY the narrow StillWorking list, so the heading cue
# this file has carried for weeks (SoftStops) was never consulted. Since the
# same day's rule change makes a fresh-chat sentence the NORMAL closing, that
# leak became the rule rather than the exception.
Assert-Case 'real Vitals ending: Ce ramane deschis + new chat' @'
## Ce ramane deschis

- **`Build installer`** si `Installer round trip` sunt **sarite** pe o rulare manuala.
- **S27-01, S27-02, S27-03, S27-05** - `todo`, datate: ultima folosire + revocare per conexiune.

Obiectivul cerut la inceput **e incheiat si verificat pe fiecare platforma**. Ce a ramas in lista e munca noua. Pentru ele, un chat nou e locul potrivit.
'@ $true
# The same ending with its diacritics restored must classify identically.
Assert-Case 'accented twin of the same ending' @'
## Ce rămâne deschis

- **S27-01, S27-02, S27-03, S27-05** - `todo`, datate: ultima folosire + revocare per conexiune.

Obiectivul cerut la început **e încheiat și verificat pe fiecare platformă**. Ce a rămas în listă e muncă nouă. Pentru ele, un chat nou e locul potrivit.
'@ $true
# Shapes measured missing on 2026-11-29 (verbatim from the transcripts).
Assert-Case 'RO Ramas dupa auth verde heading' '**Ramas dupa auth verde:** re-deploy hub/pay/web/docs (issuer codwen.com), verificare LIVE.' $true
Assert-Case 'accented Rumas dupa auth verde heading' '**Rămas după auth verde:** re-deploy hub/pay/web/docs (issuer codwen.com), verificare LIVE.' $true
Assert-Case 'RO Astept PASS apoi commit' 'Astept PASS, apoi commit pe cai explicite + `agentq land` + verificare pe continut.' $true -Kind 'wait'
Assert-Case 'EN the remaining 11 workspaces in one block' 'Accounting green (2148 tests). The remaining 11 workspaces, all in one block:' $true
Assert-Case 'EN simple present I dispatch the remaining' 'While the diagnosis runs, I dispatch the remaining three writers.' $true
Assert-Case 'RO tracker rows named as open' '**Tracker-e deschise, ca fapt:** `plan/apps-launch-CANONICAL.csv` (AL-042 mai cere o captura pe device).' $true
Assert-Case 'EN let me find (verb outside the old list)' 'The hooks are thin re-exports/wrappers. Let me find the real gesture implementations and the Select primitive.' $true
Assert-Case 'EN proactive before-running, no colon' 'Read-only audit prerequisites look OK. Checking how `TARGET_DB=prod` resolves before running it.' $true
Assert-Case 'EN I will act on the results the moment they land' 'The 6-hour watcher is launched. I''ll act on the results the moment they land.' $true -Kind wait
# The discriminating case for "ONE signal, not the narrow list": a Recommendations
# heading (a SoftStops cue this file has carried for weeks) plus a new-chat sentence.
# StillWorking does NOT know this shape, so a branch that consults only that list
# lets it through -- and the mutation suite kills exactly that mutant on this case.
Assert-Case 'SoftStops-only cue + new chat is a handoff' @'
Totul comis, testele trec.

## Recomandari

Foloseste un SA dedicat pentru worker. Orice subiect nou poate incepe intr-un chat nou.
'@ $true -Kind 'handoff'
# ... while a closure that names NO work stays allowed, cue or no cue.
Assert-Case 'closure, nothing outstanding' 'Everything requested is built, tested and pushed to `origin/main`. Anything new can begin in a fresh chat.' $false

Write-Host "`n== round 2: shapes the 7-day miss report found still escaping (2026-11-29) ==" -ForegroundColor Cyan
# Verbatim from ~/.codai/reports/stop-miss-2026-11-29.md -- every one of these was
# followed by the user typing "Continua", which is the only ground truth here.
Assert-Case 'RO wait with a bound (astept marginit)' 'Lint-ul cloud ruleaza (8 min) - normal sub incarcare. Astept marginit.' $true -Kind 'wait'
Assert-Case 'RO first-person next action (investighez)' 'Asteptarea a raportat STALLED - investighez cauza (nu mai astept).' $true
Assert-Case 'RO impersonal reflexive at the very end' 'Rebazat peste origin/main, conflict rezolvat pe docs/tracker.csv. Acum se landeaza.' $true
Assert-Case 'EN the results will resume me' 'In flight: a 9-min poll for the file, a queued holder check and the detached watcher. Their results will resume me.' $true
Assert-Case 'RO tracker pointer as the last line' 'Butoanele handoff in chat. Urmarirea de proiect este in `plan/agent-asks-sessions-prompts-CANONICAL.md`.' $true

Write-Host "`n== round 3: research-loop endings naming the next problem (user 2026-12-05) ==" -ForegroundColor Cyan
# Verbatim from four endings the user screenshotted from the frontiers research loop: each
# was ALLOWED (Block=False) and the user had to type "Continua". They close by naming the
# next problem and/or by stating the loop keeps running -- the exact "naming outstanding
# work" shape this classifier exists to block, in vocabulary no list covered.
Assert-Case 'loop: next target named' 'Continuing the loop — next target three-sum-conjecture (no probe; a work-count instrument to mirror the APSP sibling), then the 22 source-anchored rows upgraded to paper anchors.' $true
Assert-Case 'loop: next problem in the loop' "Next problem in the loop: I'm extending the berge-fulkerson-conjecture row; I'll push the exact labelled-graph range." $true
Assert-Case 'loop: the loop is resumable' 'The research latch is still armed — the loop is resumable from research/work.jsonl and the cerny-conjecture row.' $true
Assert-Case 'loop: the loop continues from here' 'The research latch is still armed, so the loop continues from here; research/work.jsonl has no open session left behind.' $true
# A genuine completion, with none of that vocabulary, must stay allowed.
Assert-Case 'loop vocabulary absent -> not blocked' 'Three problems solved and pushed to origin/main; tests pass.' $false
# idea a: broader loop / next-work nomination phrasings.
Assert-Case 'a: pick the next item' "I'll pick the next item in the registry and carry on." $true
Assert-Case 'a: picking up the next row' 'Picking up the next row now — the cerny annotation is done.' $true
Assert-Case 'a: the remaining rows' 'Registry regenerated. The remaining rows:' $true
Assert-Case 'a: onto the next problem' 'Corroborated the witnesses; onto the next problem.' $true
Assert-Case 'a: the remaining rows ARE done -> not blocked' 'Registry regenerated; the remaining rows are done and verified on origin/main.' $false
# 2026-12-05 false positive (it blocked the agent that had just fixed the hook): "Nu a ramas
# niciun element deschis" MEANS nothing is outstanding, but the bare 'ramas ... deschis' cue
# matched. The negation guards fix it; the un-negated twin must still block.
Assert-Case 'negation: nothing left open is NOT outstanding' 'Obiectivul este incheiat integral si verificat. Nu a ramas niciun element deschis la acest obiectiv.' $false
Assert-Case 'negation (accented): nothing left open' 'Obiectivul este încheiat integral și verificat. Nu a rămas niciun element deschis.' $false
Assert-Case 'contrast: a real remaining row still blocks' 'Obiectivul e incheiat. A ramas randul SC-0086 deschis, de validat.' $true

Write-Host "`n== new-chat cue without a prompt is not an ending (user 2026-11-30) ==" -ForegroundColor Cyan
# Measured over the last 30 h: 12 endings mentioned a handoff/new chat, 11 shipped no
# prompt, and only 2 of those claimed the goal was complete. The user's complaint was
# exact: "sessions say to continue in a new chat but do not give me the prompt".
Assert-Case 'RO cue + prompt only as a handoff PATH' 'Toate testele trec. Promptul gata de lipit e salvat verbatim in `/memories/repo/handoffs/2026-11-29-kodwen-xxx-nextchat.md`. Orice lucru nou incepe intr-un chat nou.' $true -Kind 'prompt'
# Either kind is correct here: the point is that it BLOCKS. (The continuation phrase
# also matches the residual-work list, so it can surface as kind 'handoff'.)
Assert-Case 'EN cue without any prompt' 'Everything landed and verified. You can continue in a new chat.' $true
Assert-Case 'RO continuation in a new chat, no prompt' 'Am livrat jumatate. Continua in chat nou cu felia a doua.' $true
Assert-Case 'RO the rest belongs in a new chat' 'Am livrat prima jumatate. Pentru restul, un chat nou e locul potrivit.' $true
# ... while the ENDORSED closure framing -- anything NEW in a new chat -- is allowed.
Assert-Case 'EN closure framing: anything new in a fresh chat' 'Everything requested is built, tested and pushed to `origin/main`. Anything new can begin in a fresh chat.' $false
Assert-Case 'RO closure framing: orice subiect nou' 'Am terminat valul. Orice subiect nou poate incepe intr-un chat nou.' $false
Assert-Case 'EN closure + new-chat cue is allowed' 'The goal is done and deployed. Anything new can begin in a fresh chat.' $false
Assert-Case 'RO closure + new-chat cue is allowed' '**Obiectivul e incheiat** - orice subiect nou poate incepe intr-un chat nou.' $false
Assert-Case 'RO closure, tracked, no prompt' 'You ticked Stop here, so nothing was applied beyond that. No project tracker or task of mine is open. Any new work can start in a fresh chat.' $false
Assert-Case 'handoff note mention alone is not a cue' 'Updated the handoff note: /memories/repo/handoffs/2026-11-29-x.md, with the traps that cost rounds.' $false
# A prompt the user CAN paste does not block, even when work is named for later: he has
# what he needs. (Work he could do HERE is still blocked -- see 'handoff with prompt but
# work remains' above; that case names work with no closure claim and no new-scope frame.)
Assert-Case 'cue WITH the prompt block is allowed' @'
Continua in chat nou cu:

```text
Goal: finish the four slices.
State: /memories/repo/handoffs/2026-11-30-x.md
```
'@ $false
# The exact edge where the two rules meet: a continuation VERB together with the
# endorsed new-scope wording. Only $NewScopeFraming keeps this allowed -- without it
# the cue fires and the turn is blocked. (Mutation 'new-scope framing ignored' pins it:
# without this case that mutant is unreachable, because the endorsed phrasings he uses
# in practice carry no continuation verb.)
Assert-Case 'continuation verb + anything-new wording is a closure' 'You can continue with anything new in a fresh chat.' $false
# ... and the mirror image, which only the prompt rule can catch: a completion CLAIM
# plus an explicit instruction to continue the work elsewhere. No SoftStops cue is
# present, so a closure exemption here would let it through (mutation 'closure suppresses
# the new-chat rule' pins exactly that).
Assert-Case 'closed goal BUT told to continue there is still blocked' '**Obiectivul e incheiat** - continua in chat nou cu felia a doua.' $true -Kind 'prompt'

Write-Host "`n== exhausted context: allowed WITH a handoff note, blocked without (user 2026-11-29) ==" -ForegroundColor Cyan
# The user's decision: an exhausted context is a real stop (blocking loops until the
# runaway guard yields), but the handoff note is not optional -- it is the whole
# recovery value of such an ending.
Assert-Case 'context limit WITH a handoff note is allowed' 'Limita de context atinsa in acest chat. Handoff-ul e scris: /memories/repo/handoffs/2026-11-29-x.md (DONE, open, next command). Opreste-te aici.' $false -Kind 'legit'
Assert-Case 'context limit WITHOUT a note is blocked' 'Nu mai am context util in acest chat, urmatorul pas e MC-19 cu refactor de scheme. Repornim mai tarziu.' $true -Kind 'context'
Assert-Case 'accented context limit without a note' 'Am atins limita de context și nu mai pot continua munca aici. Ce rămâne: două felii.' $true -Kind 'context'

Write-Host "`n== waiting for a background job (policy 2026-10-12) ==" -ForegroundColor Cyan
$tid = '9e0703f5-3632-4852-96ad-322e70f545bd'
# Each BLOCK case carries a job handle where possible, so it is caught ONLY by
# the pending-work list (mutation test removes it and must see red).
Assert-Case 'wait + then I''ll deploy and verify' "The gateway build is still running in terminal $tid; I will pick it up when it completes, then I'll deploy and verify." $true -Kind wait
Assert-Case 'wait naming terminal id, nothing else, 0 todos' "Every independent item is done. The gateway build is still running in terminal $tid (log .copilot-tmp/g/build.log); I will pick it up when it completes." $false -Kind legit-wait
Assert-Case 'same wait with 2 open todos' "Every independent item is done. The gateway build is still running in terminal $tid (log .copilot-tmp/g/build.log); I will pick it up when it completes." $true -OpenTodos 2 -Kind wait
Assert-Case 'RO astept deploy apoi verific' 'Aștept deploy-ul staging (terminal cfbe302c) să se termine, apoi verific revizia live.' $true -Kind wait
Assert-Case 'real quote: pick up + remaining categories' 'Still building; I''ll pick up when it completes (health check → storno/vat-close/… → full golden-flows → remaining categories).' $true -Kind wait
Assert-Case 'real quote: e2e running, no handle' 'The staging e2e is running again with the consent fix. I''ll pick up when the completion notification arrives.' $true -Kind wait

Write-Host "`n== should PASS: genuinely finished, or legitimately blocked ==" -ForegroundColor Cyan
$fence = [string]::new([char]96, 3)
Assert-Case 'handoff with prompt' ("The handoff is in /memories/session/x.md. Start a fresh chat with:`n`n" + $fence + "text`nGoal: finish X. State: /memories/session/x.md`n" + $fence) $false
Assert-Case 'session as auth topic' 'Rotated refresh tokens: every login now opens a new session and the old one is revoked. Tests pass.' $false
Assert-Case 'plain completion' 'Fixed the off-by-one in the pager. All 214 tests pass and typecheck is clean.' $false
# NOTE: every case below deliberately CONTAINS an ask- or soft-shaped phrase.
# Weaker wording made these pass for the wrong reason -- mutation testing
# showed that deleting the whole exemption list left the suite green, because
# nothing in the case matched a block pattern in the first place.
Assert-Case 'used askQuestions' 'Two valid approaches here. Which one do you prefer, and should I proceed once you pick?' $false -UsedAsk
Assert-Case 'needs user eyes EN' 'Rotation now pushes a fresh frame. Please try the Rotate button and tell me if it behaves, then I will commit.' $false
Assert-Case 'needs user eyes RO' 'Am schimbat originul OAuth. Zi-mi ce vezi in chrome://settings si verific mai departe. Ramane de confirmat vizual.' $false
Assert-Case 'no credentials' 'The deploy is ready. I do not have the credentials for the ANAF production certificate, so let me know when they are provisioned.' $false
Assert-Case 'async job running + Next step' 'Launched the training job on Vertex. The job is still running; I will report back when it completes. Next step: evaluate the checkpoint.' $true -Kind wait
Assert-Case 'requires manual step' 'The BIOS setting cannot be scripted - you must run this yourself from the console. Want me to write the exact keystrokes down?' $false
Assert-Case 'mentions secret as topic' 'Rotated the secret handling to use Secret Manager. All 40 call sites migrated and verified.' $false
Assert-Case 'mentions blocker as topic' 'The blocker in the parser is gone: I removed the recursive descent and tests pass.' $false
Assert-Case 'mentions cost as topic' 'Reduced the GPU hour spend from 12 to 4 by batching. Verified in the billing export.' $false

Write-Host "`n== closing contract: the status line (user 2026-12-05) ==" -ForegroundColor Cyan
$p = "`n`n" + $fence + "text`nGoal: continue with the open trackers.`n" + $fence
Assert-Case 'status DONE + prompt' ("Shipped and verified live.`n`nStatus: DONE - deployed and probed." + $p) $false -Kind done -ToolCalls 12
Assert-Case 'stare INCHEIAT diacritics + prompt' ("Am livrat.`n`n**Stare: ÎNCHEIAT** - verificat live." + $p) $false -Kind done -ToolCalls 12
Assert-Case 'status DONE + no prompt needed' "Fixed and verified.`n`nStatus: DONE - tests green, deployed.`nNo prompt needed." $false -Kind done -ToolCalls 9
Assert-Case 'stare INCHEIAT + niciun prompt' "Reparat.`n`nStare: ÎNCHEIAT - verificat.`nNiciun prompt necesar." $false -Kind done -ToolCalls 9
Assert-Case 'status DONE alone' "Fixed it.`n`nStatus: DONE - tests green." $true -Kind status -ToolCalls 9
Assert-Case 'status DONE + no prompt but todos open' "Fixed it.`n`nStatus: DONE.`nNo prompt needed." $true -Kind closure -OpenTodos 2 -ToolCalls 9
Assert-Case 'status DONE + announced next step' "All green. Now mirror the gate check, then commit.`n`nStatus: DONE.`nNo prompt needed." $true -ToolCalls 9
Assert-Case 'status BLOCKED + reason' 'Status: BLOCKED - the ANAF certificate is held by the owner; uploading it to Secret Manager unblocks the deploy.' $false -Kind legit -ToolCalls 9
Assert-Case 'stare BLOCAT without reason' "Am facut ce se putea.`n`nStare: BLOCAT" $true -Kind status -ToolCalls 9
Assert-Case 'status HANDOFF + prompt' ("Context is nearly full.`n`nStatus: HANDOFF - context budget." + $p) $false -Kind handoff-ok -ToolCalls 40
Assert-Case 'status HANDOFF without prompt' "Context is nearly full.`n`nStatus: HANDOFF - context budget." $true -Kind prompt -ToolCalls 40
Assert-Case 'status IN PROGRESS' "Halfway through.`n`nStatus: IN PROGRESS - 3 of 7 files." $true -Kind soft -ToolCalls 9
Assert-Case 'status inside the fenced prompt does not count' ("Done with part one." + "`n`n" + $fence + "text`nStatus: DONE`n" + $fence) $true -Kind status -ToolCalls 9
Assert-Case 'last status line wins' ("Status: IN PROGRESS`n`nFinished the rest.`n`nStatus: DONE - verified.`nNo prompt needed.") $false -Kind done -ToolCalls 9
# Verbatim kind=none misses from ~/.codai/reports/stop-miss-2026-12-05.md (each answered with "continua").
Assert-Case 'miss: state lives in memories' 'State lives in /memories/session/glm-eval.md and the scratch dir; the job is running on Vertex.' $true -Kind status -ToolCalls 23
Assert-Case 'miss: pornesc iterarea' 'Iteratia 67 e verde. Pornesc iterarea 68.' $true -ToolCalls 15
Assert-Case 'no status, real work, plain report' 'Fixed the off-by-one in the pager. All 214 tests pass and typecheck is clean.' $true -Kind status -ToolCalls 6
Assert-Case 'no status, Q&A from two lookups' 'The pager is in src/pager.ts; it caps at 50 rows.' $false -ToolCalls 2
Assert-Case 'no status, tool count unknown' 'The pager is in src/pager.ts; it caps at 50 rows.' $false

Write-Host "`n== closing contract: act on the askQuestions answer (owner 2026-12-19) ==" -ForegroundColor Cyan
# Verbatim from the 2026-12-19 session: the user picked "integration + real benchmark, 100 USD" in
# askQuestions, no tool ran after the answer, and the turn closed DONE with that very work as the
# next-chat prompt (kind=done, allowed). Without -AskIdle the same texts keep their old verdicts.
$pEmpirio = "`n`n" + $fence + "text`nImplementează integrarea EmpirioLabs în Kodwen pentru training și inferență și execută benchmarkul GPU real fără a depăși bugetul total de 100 USD.`n" + $fence
$doneEmpirio = 'Stare: INCHEIAT - Am verificat răspunsurile tale și am confirmat integrarea EmpirioLabs cu benchmark real și plafonul de 100 USD.' + $pEmpirio
$confirmEmpirio = "Confirmat, Dragos:`n`n- **EmpirioLabs:** integrare completă în Kodwen și benchmark real pe GPU.`n- **Buget maxim autorizat:** 100 USD.`n- **Modele prioritare:** nespecificate, rămân de stabilit.`n`nBugetul de 100 USD reprezintă plafonul maxim, nu o obligație de cheltuire integrală."
Assert-Case 'answered ask, nothing after: DONE + its own choice as prompt' $doneEmpirio $true -Kind act -ToolCalls 3 -AskIdle
Assert-Case 'no answered ask: the same DONE + prompt still passes' $doneEmpirio $false -Kind done -ToolCalls 3
Assert-Case 'answered ask, nothing after: DONE + no prompt needed' "Confirmat.`n`nStatus: DONE - answers recorded.`nNo prompt needed." $true -Kind act -ToolCalls 3 -AskIdle
Assert-Case 'answered ask, nothing after: no status line reads as act' $confirmEmpirio $true -Kind act -ToolCalls 3 -AskIdle
Assert-Case 'no answered ask: the same summary is a status block' $confirmEmpirio $true -Kind status -ToolCalls 3
Assert-Case 'answered ask, user chose to wait: BLOCKED + reason' 'Status: BLOCKED - you chose in askQuestions to wait for the Empirio quota before any GPU spend.' $false -Kind legit -ToolCalls 3 -AskIdle
Assert-Case 'answered ask, few tools, no status: not a new block' 'Noted: Empirio first, budget 100 USD.' $false -ToolCalls 1 -AskIdle

Write-Host "`n== closing contract: a status line the contract does not know (2026-12-19) ==" -ForegroundColor Cyan
# Verbatim live endings that were told "carries no status line" although they carried one.
Assert-Case 'stare PARTIAL is named, not called missing' "**Stare: PARȚIAL.** Inventarierea celor 75 de instrumente este finalizată. Verificarea modificărilor, testarea ``view_image`` și curățarea artefactelor temporare rămân neconfirmate." $true -Kind status -ToolCalls 14
$partialReason = Get-StopBlockReason -Kind status
if ($partialReason -match "value 'PARTIAL'" -and $partialReason -notmatch 'carries no status line') {
    $script:Pass++; if (-not $Quiet) { Write-Host '  PASS  status reason names the value it read' -ForegroundColor DarkGreen }
} else { $script:Fail++; Write-Host "  FAIL  status reason names the value it read: $($partialReason.Substring(0, [Math]::Min(160, $partialReason.Length)))" -ForegroundColor Red }
Assert-Case 'STATUS: IN CURS is in progress' '**STATUS: ÎN CURS — recuperare confirmată, remediere și validare restante.**' $true -Kind soft -ToolCalls 9
Assert-Case 'Stadiu: INCHEIAT + niciun prompt' "Verificat live.`n`nStadiu: ÎNCHEIAT - testele trec.`nNiciun prompt necesar." $false -Kind done -ToolCalls 9

Write-Host "`n== block reasons render exactly as written (2026-12-19) ==" -ForegroundColor Cyan
# A fence inside a DOUBLE-quoted PowerShell string is "``" + "`t" + "ext": five reasons told agents to ship
# a "fenced `<TAB>ext prompt", so the fence tag the classifier requires never reached them.
foreach ($k in 'ask', 'soft', 'handoff', 'wait', 'context', 'prompt', 'closure', 'status', 'act') {
    $r = Get-StopBlockReason -Kind $k
    $ctl = [regex]::Matches($r, '[\x00-\x09\x0B-\x1F]').Count
    $fenceOk = ($r -notmatch 'fenced') -or $r.Contains($fence + 'text')
    if ($ctl -eq 0 -and $fenceOk) { $script:Pass++; if (-not $Quiet) { Write-Host "  PASS  reason '$k' renders as written" -ForegroundColor DarkGreen } }
    else { $script:Fail++; Write-Host "  FAIL  reason '$k': $ctl control char(s), fence tag intact=$fenceOk" -ForegroundColor Red }
}

Write-Host "`n== end-to-end through the hook process ==" -ForegroundColor Cyan
# Exercise the same engine as this suite, including the legacy VS Code host.
$hookShell = if ($PSVersionTable.PSEdition -eq 'Desktop') {
    Join-Path $PSHOME 'powershell.exe'
} elseif ($env:OS -eq 'Windows_NT') {
    Join-Path $PSHOME 'pwsh.exe'
} else { Join-Path $PSHOME 'pwsh' }
$script:TestSessionIds = @()
function Invoke-Hook([hashtable]$Payload) {
    if ($Payload.session_id) { $script:TestSessionIds += [string]$Payload.session_id }
    # A fixture that vanished makes the hook exit 0 with no decision (its
    # Test-Path guard skips the transcript, $text stays empty). Measured
    # 2026-11-24: that produced a red "wanted True, got False" on a case whose
    # logic was fine, and once a hook crash (exit 1) when the file disappeared
    # between the hook's own Test-Path and its StreamReader. Say it out loud
    # rather than reporting it as a classifier verdict.
    if ($Payload.transcript_path -and -not (Test-Path -LiteralPath $Payload.transcript_path)) {
        $script:Fail++
        Write-Host "  FAIL  fixture missing before hook start: $($Payload.transcript_path)" -ForegroundColor Red
    }
    # PS 5.1 promotes native stderr to NativeCommandError even for a valid
    # block (exit 0 + one JSON document). Capture both pipes independently.
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $hookShell
    $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $hook + '"'
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    # JSON escapes preserve Unicode on legacy consoles with ANSI stdin.
    $json = $Payload | ConvertTo-Json -Compress -Depth 6
    $json = [regex]::Replace($json, '[^\x00-\x7F]', [Text.RegularExpressions.MatchEvaluator]{ param($m) '\u' + ([int][char]$m.Value[0]).ToString('x4') })
    # One retry per invocation. Measured 2026-11-24 on UNCHANGED code: two runs
    # of this suite gave PASS 96 FAIL 0 and PASS 95 FAIL 1 with a different
    # failing case, and a third run aborted mid-way. The hook had not changed --
    # the machine had (a dozen background jobs). The old code threw on the first
    # timeout, which either killed the whole run or reported "wanted True, got
    # False" and blamed the classifier for the load. Retrying separates the two,
    # and a genuine overrun is named a TIMEOUT, because that needs a different
    # fix than a wrong verdict.
    $script:LastHookTimedOut = $false
    # The registered budget, not a guess: ~/.copilot/hooks/codai-hooks.json
    # gives this Stop hook timeoutSec 10. The suite used to hardcode 5000ms,
    # which is STRICTER than production and therefore invented failures on a
    # loaded machine (measured 2026-11-24: two runs, both attempts over 5s,
    # while a dozen background jobs ran). Keep the real number and let
    # CODAI_HOOK_TEST_TIMEOUT_MS tighten it on purpose.
    $limit = if ($env:CODAI_HOOK_TEST_TIMEOUT_MS) { [int]$env:CODAI_HOOK_TEST_TIMEOUT_MS } else { 10000 }
    foreach ($attempt in 1..2) {
        $process = [Diagnostics.Process]::new(); $process.StartInfo = $start
        $sw = [Diagnostics.Stopwatch]::StartNew()
        try {
            [void]$process.Start()
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.StandardInput.WriteLine($json); $process.StandardInput.Close()
            if (-not $process.WaitForExit($limit)) {
                $process.Kill(); $sw.Stop(); $script:LastHookMs = $sw.ElapsedMilliseconds
                if ($attempt -lt 2) { continue }
                $script:LastHookTimedOut = $true; $script:Fail++
                Write-Host "  FAIL  hook exceeded its ${limit}ms budget on both attempts (machine load, not a verdict)" -ForegroundColor Red
                return ''
            }
            $sw.Stop(); $script:LastHookMs = $sw.ElapsedMilliseconds
            $errorText = $stderr.GetAwaiter().GetResult()
            if ($process.ExitCode -ne 0) { throw "Hook process failed with exit code $($process.ExitCode): $errorText" }
            return $stdout.GetAwaiter().GetResult()
        } finally { $process.Dispose() }
    }
}

$out = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
    assistant_response = 'Done. Want me to continue with the rest?' }
if ("$out" -match '"decision":"block"') { $script:Pass++; Write-Host '  PASS  e2e blocks an ask' -ForegroundColor DarkGreen }
else { $script:Fail++; Write-Host "  FAIL  e2e blocks an ask (got: $out)" -ForegroundColor Red }

# Exactly ONE JSON object, or VS Code ignores it.
$objs = @("$out".Split("`n") | Where-Object { $_.Trim() })
if ($objs.Count -eq 1) { $script:Pass++; Write-Host '  PASS  emits exactly one JSON object' -ForegroundColor DarkGreen }
else { $script:Fail++; Write-Host "  FAIL  emitted $($objs.Count) lines" -ForegroundColor Red }

$out = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $true
    assistant_response = 'Done. Want me to continue with the rest?' }
if (-not "$out".Trim()) { $script:Pass++; Write-Host '  PASS  runaway guard yields' -ForegroundColor DarkGreen }
else { $script:Fail++; Write-Host "  FAIL  runaway guard did not yield (got: $out)" -ForegroundColor Red }

$out = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
    assistant_response = 'Fixed the off-by-one. All 214 tests pass.' }
if (-not "$out".Trim()) { $script:Pass++; Write-Host '  PASS  clean ending is not blocked' -ForegroundColor DarkGreen }
else { $script:Fail++; Write-Host "  FAIL  blocked a clean ending (got: $out)" -ForegroundColor Red }

# --- the payload itself: empty or malformed must fail OPEN (2026-11-30) ----------------
# The hook reads its payload with a try/catch and `exit 0`, but nothing pinned it: a change
# that turned a parse failure into a crash would make EVERY turn in a session error, which is
# exactly the shape of the incident this round exists for. A raw-payload runner is needed
# because Invoke-Hook always sends valid JSON.
function Invoke-HookRaw([string]$Raw) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $hookShell
    $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $hook + '"'
    $start.UseShellExecute = $false; $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true; $start.RedirectStandardOutput = $true; $start.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::new(); $proc.StartInfo = $start
    try {
        [void]$proc.Start()
        $so = $proc.StandardOutput.ReadToEndAsync(); $se = $proc.StandardError.ReadToEndAsync()
        if ($Raw) { $proc.StandardInput.Write($Raw) }
        $proc.StandardInput.Close()
        [void]$proc.WaitForExit(15000)
        return [pscustomobject]@{ Code = $proc.ExitCode; Out = $so.GetAwaiter().GetResult() }
    }
    finally { $proc.Dispose() }
}
foreach ($raw in @('', '{ not json at all', '{"hook_event_name":"Stop"')) {
    $r = Invoke-HookRaw $raw
    $label = if ($raw) { $raw } else { '(empty stdin)' }
    if ($r.Code -eq 0 -and -not "$($r.Out)".Trim()) { $script:Pass++; Write-Host "  PASS  malformed payload fails open: $label" -ForegroundColor DarkGreen }
    else { $script:Fail++; Write-Host "  FAIL  malformed payload: '$label' -> exit $($r.Code) out [$($r.Out)]" -ForegroundColor Red }
}
# --- a broken classifier must NOT take the hook down (2026-11-30) ------------
# The live incident again, asserted end to end: a module that does not parse must
# leave the hook failing OPEN (no decision, exit 0) and must leave a marker behind.
# The parse guard above cannot cover this route -- the module here is broken AFTER
# the guard ran, exactly as a hand edit to the installed copy does. If the hook
# instead errors, EVERY turn in every session dies, which is strictly worse than
# letting one bail-out through.
# INSIDE the per-run state dir this suite already removes. The first version made its own
# %TEMP%\stopbroken-<pid>, and that was a REAL defect the land gate caught (2026-11-30): the file runs
# in every land and install gate, so it littered the machine, and check-stop-suite-litter.mjs pins the
# suite's root count at two -- its mutation arm asserts that deleting the literal cleanup lines leaves
# exactly two unremoved roots. A third root fails BOTH of its checks, correctly.
$brokenDir = Join-Path $env:CODAI_STOP_STATE_DIR 'broken-fixture'
New-Item -ItemType Directory -Force -Path (Join-Path $brokenDir 'lib') | Out-Null
Copy-Item $hook (Join-Path $brokenDir 'no-permission-stop.ps1') -Force
Copy-Item $classifierPath (Join-Path $brokenDir 'lib\StopClassifier.psm1') -Force
# The syntax error is built from pieces: a literal trailing comma in THIS file would
# break the suite instead of the fixture.
$nl2 = [char]10
Add-Content -LiteralPath (Join-Path $brokenDir 'lib\StopClassifier.psm1') -Value ("`$script:Broken = @(" + $nl2 + "    'a'," + $nl2 + ")" + $nl2)
$savedHook = $hook
$savedState = $env:CODAI_STOP_STATE_DIR
$markerDir = Join-Path $brokenDir 'state'
New-Item -ItemType Directory -Force -Path $markerDir | Out-Null
$env:CODAI_STOP_STATE_DIR = $markerDir
$hook = Join-Path $brokenDir 'no-permission-stop.ps1'
$failOpen = $false
try {
    $o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
        assistant_response = 'Done. Want me to continue with the rest?' }
    if (-not "$o".Trim()) { $failOpen = $true }
}
catch { $failOpen = $false }
finally {
    $hook = $savedHook
    if ($savedState) { $env:CODAI_STOP_STATE_DIR = $savedState } else { Remove-Item Env:CODAI_STOP_STATE_DIR -EA SilentlyContinue }
}
$marker = Join-Path $markerDir 'classifier-load-error.txt'
if ($failOpen -and (Test-Path -LiteralPath $marker)) {
    $script:Pass++; Write-Host '  PASS  a broken classifier fails OPEN and leaves a marker' -ForegroundColor DarkGreen
}
else {
    $script:Fail++
    Write-Host "  FAIL  broken classifier: failOpen=$failOpen marker=$(Test-Path -LiteralPath $marker) - a broken module must not error on every turn" -ForegroundColor Red
}
Remove-Item -LiteralPath $brokenDir -Recurse -Force -EA SilentlyContinue

# --- runaway guard, the disk-backed one -----------------------------------
# stop_hook_active is ALWAYS false in VS Code (measured: 188 false, 0 true),
# so the payload-based guard is dead there. Without a counter of our own, an
# ending the classifier cannot be talked out of gets blocked forever and the
# session freezes -- neither continuing nor stopping.
$sid = "test-$([guid]::NewGuid())"
$stateFile = Join-Path $HOME ".codai\stop-state\$sid.txt"
Remove-Item $stateFile -Force -EA SilentlyContinue

$bad = 'Done. Want me to continue with the rest?'
$results = 1..5 | ForEach-Object {
    $o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
        session_id = $sid; assistant_response = $bad }
    if ("$o" -match '"decision":"block"') { 'block' } else { 'yield' }
}
$blocks = @($results | Where-Object { $_ -eq 'block' }).Count
# Expected shape: block,block,block,yield,yield -- and it must STAY yielded.
# An early version reset the counter on yield, giving block,block,block,yield,
# block, which traps the user just as effectively as a pure loop.
$shape = $results -join ','
if ($shape -eq 'block,block,block,yield,yield') {
    $script:Pass++; Write-Host "  PASS  yields after 3 blocks and stays yielded ($shape)" -ForegroundColor DarkGreen
}
else {
    $script:Fail++; Write-Host "  FAIL  expected block,block,block,yield,yield - got: $shape" -ForegroundColor Red
}

# A clean ending must reset the streak, so long sessions are not penalised for
# an earlier rough patch.
Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
    session_id = $sid; assistant_response = 'All 214 tests pass and typecheck is clean.' } | Out-Null
$o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
    session_id = $sid; assistant_response = $bad }
if ("$o" -match '"decision":"block"') { $script:Pass++; Write-Host '  PASS  clean ending resets the streak' -ForegroundColor DarkGreen }
else { $script:Fail++; Write-Host '  FAIL  streak not reset by a clean ending' -ForegroundColor Red }
Remove-Item $stateFile -Force -EA SilentlyContinue

# The hook must never take anywhere near its 5s timeout. A hook that overruns
# is KILLED, and the turn then neither continues nor stops -- the freeze the
# user reported was check-ripple taking 70s against a 15s budget.
$bigT = Get-ChildItem "$env:APPDATA\Code - Insiders\User\workspaceStorage" -Recurse -Filter '*.jsonl' -EA SilentlyContinue |
    Where-Object { $_.FullName -like '*transcripts*' } | Sort-Object Length -Descending | Select-Object -First 1
if ($bigT) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false; transcript_path = $bigT.FullName } | Out-Null
    $sw.Stop()
    # Two thresholds, because only one of them is a real failure. 5000ms is
    # where VS Code kills the hook and the turn freezes; 2500ms was a comfort
    # line that turned machine load into a red build. Measured 2026-11-24: this
    # case "failed" at 2839ms purely because a dozen background jobs shared the
    # box -- a red that teaches the reader to ignore red. Set
    # CODAI_HOOK_PERF_STRICT=1 on a quiet machine to get the old behaviour.
    $ms = $sw.ElapsedMilliseconds
    # 10000 is the budget codai-hooks.json actually registers (timeoutSec 10);
    # 2500 is the comfort line. CODAI_HOOK_PERF_STRICT=1 restores the strict
    # 2500 threshold for a quiet machine.
    $comfort = if ($env:CODAI_HOOK_PERF_STRICT -eq '1') { 2500 } else { 10000 }
    # A killed process is already reported by Invoke-Hook, so this assertion is SKIPPED --
    # but the suite must not `return`. A top-level return ends the script with exit code 0,
    # which discards every FAIL already recorded AND skips every case below (measured
    # 2026-11-30: a forced hook timeout made the suite exit 0 while its own case had just
    # failed, which is how the mutation harness reported a FALSE SURVIVED and how a real
    # regression would hide on a loaded box). Skip the measurement, keep the verdict.
    if (-not $script:LastHookTimedOut) {
        if ($ms -lt 2500) {
            $script:Pass++; Write-Host "  PASS  runs in ${ms}ms on a $([math]::Round($bigT.Length/1MB))MB transcript" -ForegroundColor DarkGreen
        }
        elseif ($ms -lt $comfort) {
            $script:Pass++; Write-Host "  SLOW  ${ms}ms - under the registered 10s kill, above the 2.5s comfort line (machine load)" -ForegroundColor Yellow
        }
        else {
            $script:Fail++; Write-Host "  FAIL  took ${ms}ms - at or past the registered 10s kill; the turn would freeze" -ForegroundColor Red
        }
    }
}

# --- unfinished todos, read from a transcript ------------------------------
# The user's report: "mai are todo-uri de facut in lista dar nu vrea sa
# continue". A tidy summary sails past every prose heuristic, so the todo list
# is the only objective evidence. Event shape verified against real
# transcripts: tool.execution_start with data.toolName = manage_todo_list and
# data.arguments.todoList = [{id,title,status}].
Write-Host "`n== unfinished todos block the ending ==" -ForegroundColor Cyan

function New-Transcript {
    param([object[]]$Todos, [string]$Ending, [switch]$WithAsk, [switch]$NoUserEvent, [switch]$AskAnswered, [switch]$AskDismissed, [switch]$ToolAfterAsk)
    # Fixtures live in a per-PROCESS directory, not loose in %TEMP% under a
    # shared name pattern. Root cause of this suite's flakiness, measured
    # 2026-11-24: an older copy of this very file, installed at
    # ~/.copilot/hooks/, ended with
    #   Get-ChildItem $env:TEMP -Filter 'stoptest-*.jsonl' | Remove-Item -Force
    # so any concurrent run of that other copy deleted this run's fixtures
    # mid-flight. The hook then found no transcript (its Test-Path guard skips
    # it, $text stays empty, exit 0 with no decision) or crashed in its
    # StreamReader, and the suite reported "wanted True, got False" -- a red
    # pointing at the classifier for someone else's cleanup. Nothing wildcarded
    # across processes can reach stoptest-<pid>\.
    $dir = Join-Path $env:TEMP "stoptest-$PID"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $script:TestTranscriptDir = $dir
    $path = Join-Path $dir "$([guid]::NewGuid()).jsonl"
    $ev = @()
    if (-not $NoUserEvent) { $ev += @{ type = 'user.message'; data = @{ content = 'do the plan' } } }
    if ($Todos) {
        $ev += @{ type = 'tool.execution_start'; data = @{
                toolCallId = 'x'; toolName = 'manage_todo_list'
                arguments  = @{ todoList = $Todos } } }
    }
    if ($WithAsk) {
        $ev += @{ type = 'tool.execution_start'; data = @{ toolCallId = 'q'; toolName = 'vscode_askQuestions'; arguments = @{} } }
    }
    # The VS Code shape (2026-12-19 transcript): the completion carries only toolCallId + success.
    if ($AskAnswered -or $AskDismissed) {
        $ev += @{ type = 'tool.execution_start'; data = @{ toolCallId = 'qa'; toolName = 'vscode_askQuestions'; arguments = @{} } }
        $ev += @{ type = 'tool.execution_complete'; data = @{ toolCallId = 'qa'; success = (-not $AskDismissed) } }
        if ($ToolAfterAsk) {
            $ev += @{ type = 'tool.execution_start'; data = @{ toolCallId = 'w'; toolName = 'create_file'; arguments = @{} } }
            $ev += @{ type = 'tool.execution_complete'; data = @{ toolCallId = 'w'; success = $true } }
        }
    }
    $ev += @{ type = 'assistant.message'; data = @{ content = $Ending } }
    $lines = $ev | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 8 }
    Set-Content $path -Value $lines -Encoding utf8
    $script:TestTranscripts += $path
    $path
}
$script:TestTranscripts = @()

function Test-Transcript {
    param([string]$Name, [string]$Path, [bool]$ShouldBlock, [string]$Session)
    $sid = if ($Session) { $Session } else { "t-$([guid]::NewGuid())" }
    Remove-Item (Join-Path $HOME ".codai\stop-state\$sid.txt") -Force -EA SilentlyContinue
    $out = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
        session_id = $sid; transcript_path = $Path }
    # A killed process already failed at the harness level; asserting a verdict
    # from it would blame the classifier for the machine's load.
    if ($script:LastHookTimedOut) { return }
    $blocked = "$out" -match '"decision":"block"'
    if ($blocked -eq $ShouldBlock) { $script:Pass++; Write-Host "  PASS  $Name" -ForegroundColor DarkGreen }
    else { $script:Fail++; Write-Host "  FAIL  $Name (blocked=$blocked, wanted $ShouldBlock, $($script:LastHookMs)ms)" -ForegroundColor Red }
}

$clean = 'Done. Migration applied and all 214 tests pass; typecheck is clean.'

$openList = @(
    @{ id = 1; title = 'Commit all work'; status = 'completed' }
    @{ id = 2; title = 'Migrate dev/staging/prod'; status = 'in-progress' }
    @{ id = 3; title = 'Verify all services live'; status = 'not-started' }
)
Test-Transcript 'open todos block a clean-looking ending' (New-Transcript -Todos $openList -Ending $clean) $true

$doneList = @(
    @{ id = 1; title = 'Commit all work'; status = 'completed' }
    @{ id = 2; title = 'Migrate dev/staging/prod'; status = 'completed' }
)
Test-Transcript 'all todos complete -> not blocked' (New-Transcript -Todos $doneList -Ending $clean) $false
Test-Transcript 'no todo list at all -> not blocked' (New-Transcript -Ending $clean) $false
Test-Transcript 'open todos + askQuestions -> not blocked' `
    (New-Transcript -Todos $openList -Ending 'Which environment first?' -WithAsk) $false
Test-Transcript 'real external blocker with open todos -> not blocked' `
    (New-Transcript -Todos $openList -Ending 'I do not have the credentials for the production certificate.') $false
Test-Transcript 'assistant-only transcript without progress does not crash' `
    (New-Transcript -Ending 'Inserez cele două teste.' -NoUserEvent) $true
Test-Transcript 'assistant-only finished transcript does not crash' `
    (New-Transcript -Ending $clean -NoUserEvent) $false

# 2026-12-19 (owner decision), through the real hook process: the transcript facts reach the classifier.
Test-Transcript 'answered askQuestions, nothing after, DONE + its choice as prompt -> blocked' `
    (New-Transcript -Ending $doneEmpirio -AskAnswered) $true
Test-Transcript 'answered askQuestions, a tool ran after, DONE + prompt -> not blocked' `
    (New-Transcript -Ending $doneEmpirio -AskAnswered -ToolAfterAsk) $false
Test-Transcript 'dismissed askQuestions, DONE + prompt -> not blocked' `
    (New-Transcript -Ending $doneEmpirio -AskDismissed) $false

# A wait ending with open todos must get the WAIT reason, not the generic todo
# message: the agent needs to hear "a background job is not a pause".
$waitEnding = "Every independent item is done. The gateway build is still running in terminal $tid (log .copilot-tmp/g/build.log); I will pick it up when it completes."
$sidW = "wait-$([guid]::NewGuid())"
$o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false; session_id = $sidW
    transcript_path = (New-Transcript -Todos $openList -Ending $waitEnding) }
if ("$o" -match '"decision":"block"' -and "$o" -match 'background job is not a pause' -and "$o" -match 'Verify all services live') {
    $script:Pass++; Write-Host '  PASS  wait + open todos -> wait reason (with todo names)' -ForegroundColor DarkGreen
}
else { $script:Fail++; Write-Host "  FAIL  wait + open todos reason (got: $o)" -ForegroundColor Red }
Remove-Item (Join-Path $HOME ".codai\stop-state\$sidW.txt") -Force -EA SilentlyContinue
Test-Transcript 'legit wait, all todos complete -> not blocked' (New-Transcript -Todos $doneList -Ending $waitEnding) $false

# 2026-12-02: the PLUMBING, not just the classifier. Every earlier repo-tracker case calls
# Test-TurnEndsBadly DIRECTLY with a hand-supplied -RepoRoot, so the LIVE path (Stop payload
# -> $payload.cwd -> the index read -> a block naming the repo rows) was never exercised --
# and it had never fired live (the state's REPO TRACKER count was 0). This drives the REAL
# hook with cwd set, so a broken cwd read is RED here instead of silently dead in production.
$trkDir2 = Join-Path $env:CODAI_STOP_STATE_DIR 'repo-tracker2'
$trkRepo2 = Join-Path $trkDir2 'codai'
New-Item -ItemType Directory -Force -Path $trkRepo2 | Out-Null
$trkIndex2 = Join-Path $trkDir2 'index.json'
$idx2 = [pscustomobject]@{ version = 1; generatedAt = '2026-12-02T00:00:00Z'
    repos = @([pscustomobject]@{ repo = 'codai'; root = $trkRepo2; git = $null; rootIssue = $null
            trackers = @([pscustomobject]@{ id = 'codai'; file = 'plan/codai-CANONICAL.csv'; countsByStatus = [pscustomobject]@{ done = 200; todo = 31; 'in-progress' = 21 } })
            drift = $null }) }
[IO.File]::WriteAllText($trkIndex2, ($idx2 | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
$env:CODAI_TRACKER_INDEX = $trkIndex2
$pipeSid = "pipe-$([guid]::NewGuid())"
$pipeT = New-Transcript -Ending 'Goal **complete**. The burn-down landed; other trackers remain open.'
$pipeOut = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false; session_id = $pipeSid; transcript_path = $pipeT; cwd = $trkRepo2 }
if (-not $script:LastHookTimedOut) {
    if ("$pipeOut" -match '"decision":"block"' -and "$pipeOut" -match 'REPO TRACKER' -and "$pipeOut" -match 'codai') {
        $script:Pass++; Write-Host '  PASS  payload cwd reaches the repo-tracker fact (plumbing)' -ForegroundColor DarkGreen
    }
    else { $script:Fail++; Write-Host "  FAIL  the Stop payload cwd never reached the tracker fact (got: $($pipeOut.Substring(0,[Math]::Min(160,"$pipeOut".Length))))" -ForegroundColor Red }
}
Remove-Item (Join-Path $HOME ".codai\stop-state\$pipeSid.txt") -Force -EA SilentlyContinue
if ($prevTrkIndex) { $env:CODAI_TRACKER_INDEX = $prevTrkIndex } else { Remove-Item Env:CODAI_TRACKER_INDEX -ErrorAction SilentlyContinue }

# A real AXIOM session had its last todo write 1,259 events before the stop.
# Events are appended with ONE .NET write each, never Add-Content -Encoding utf8 per event: under Windows
# PowerShell 5.1 that cmdlet threw "Stream was not readable" on this fixture (2026-12-19), which ended the
# 5.1 run of the whole suite here - every case below had never run in the engine VS Code uses.
function Add-TranscriptEvents([string]$Path, [object[]]$Events) {
    $lines = @($Events | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 8 })
    [IO.File]::AppendAllText($Path, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
}
$longPlan = New-Transcript -Todos $openList -Ending $clean
Add-TranscriptEvents $longPlan @(1..1260 | ForEach-Object { @{ type = 'tool.execution_complete'; data = @{ toolCallId = "read-$_"; success = $true } } })
Add-TranscriptEvents $longPlan @(@{ type = 'assistant.message'; data = @{ content = $clean } })
Test-Transcript 'old open plan survives more than 1200 later events' $longPlan $true
Add-TranscriptEvents $longPlan @(
    @{ type = 'tool.execution_start'; data = @{ toolName = 'manage_todo_list'; arguments = @{ todoList = @() } } }
    @{ type = 'tool.execution_complete'; data = @{ toolName = 'manage_todo_list'; success = $true } }
    @{ type = 'assistant.message'; data = @{ content = $clean } }
)
Test-Transcript 'empty declaration clears old plan even when completion has no arguments' $longPlan $false

# The todo path must obey the same runaway counter, or it re-creates the freeze.
$sid = "todoloop-$([guid]::NewGuid())"
$p = New-Transcript -Todos $openList -Ending $clean
Remove-Item (Join-Path $HOME ".codai\stop-state\$sid.txt") -Force -EA SilentlyContinue
$shape = (1..5 | ForEach-Object {
        $o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $false
            session_id = $sid; transcript_path = $p }
        if ("$o" -match '"decision":"block"') { 'block' } else { 'yield' }
    }) -join ','
if ($shape -eq 'block,block,block,yield,yield') {
    $script:Pass++; Write-Host "  PASS  todo blocks obey the runaway guard ($shape)" -ForegroundColor DarkGreen
}
else { $script:Fail++; Write-Host "  FAIL  todo loop shape: $shape" -ForegroundColor Red }
Remove-Item (Join-Path $HOME ".codai\stop-state\$sid.txt") -Force -EA SilentlyContinue
foreach ($testTranscript in $script:TestTranscripts) { Remove-Item -LiteralPath $testTranscript -Force -EA SilentlyContinue }
if ($script:TestTranscriptDir) { Remove-Item -LiteralPath $script:TestTranscriptDir -Recurse -Force -EA SilentlyContinue }

Write-Host ""

# 2026-10-15 real after-policy misses (session ids in comments)
Assert-Case 'EN wait resume-when (8175664f)' "Both are still running. I'll end the turn here and resume when the notifications arrive." $true -Kind 'wait'
Assert-Case 'EN be notified bare (aea90a28)' "I'll be notified when the wait returns." $true -Kind 'wait'
Assert-Case 'EN waiter completes (8175664f)' "The commit gate is still running; I'll resume when its waiter completes." $true -Kind 'wait'
Assert-Case 'EN waiting on gate (5d370c39)' "Nothing independent is left, so I'm waiting on the gate. The notification will arrive." $true -Kind 'wait'
Assert-Case 'EN two jobs notified (77d21089)' "I'm waiting on two background jobs; I'll be notified when either terminal finishes." $true -Kind 'wait'
Assert-Case 'RO pasii ramasi astept (87a9e7e5)' "**Pașii rămași:**`n1. Aștept ca release-ul să treacă de staging, canary și prod complet.`n2. Rulez probele" $true -Kind 'wait'
Assert-Case 'EN named CI ids pass (5d370c39)' "The IBM probe, ci 38571220322 and the sharded e2e 38571225625 are all running; I'll continue when they report." $false -Kind 'legit-wait'
Assert-Case 'EN done report not wait' "All 12 tests pass and the fix is landed on main as 6f5c99c94." $false -Kind 'none'

# 2026-11-24: measured over the local session store (1610 sessions / 24988 turns).
# Before Nov 12, 65.2% of short human turns were a bare "continua" (1982 of 3038);
# from Nov 17 it is 22.9% (50 of 218) -- the Stop hooks work. These are the exact
# endings that still cost a round trip in the Nov 17+ window.
Assert-Case 'RO revin automat cand se incheie jobul' 'Regulile sunt comise si impinse. Revin automat cand se incheie jobul, ca sa confirm verdictul nightly-ului.' $true -Kind 'wait'
Assert-Case 'RO revin cu rezultatul' 'Am pornit promote-ul in coada partajata. Revin cu rezultatul imediat ce se termina.' $true -Kind 'wait'
Assert-Case 'RO stau la wait' 'Am dat drumul la cele doua deploy-uri si stau la wait#1.' $true -Kind 'wait'
Assert-Case 'RO te anunt cand se termina' 'Nu am atins nimic in prod. Te anunt cand se termina build-ul.' $true -Kind 'wait'
Assert-Case 'EN I will report back (bare)' 'The train job is queued. I will report back.' $true -Kind 'wait'
# The negative: a finished turn that happens to use the same verbs must stay allowed.
Assert-Case 'RO revenire folosita ca substantiv' 'Nu mai astept nimic: cele 12 teste trec, fixul e pe main in 6f5c99c94.' $false -Kind 'none'

# 2026-11-24: 19 turns in the store end the turn waiting for an answer the user
# never received ("intreaba-ma din nou acele intrebari si continua lucrul").
Assert-Case 'EN pending on your side' 'The question round is pending on your side; I will wait for your answers before starting @afti/ai.' $true -Kind 'ask'
Assert-Case 'EN waiting for your answers (no ask tool)' 'Nothing else to do here. Waiting for your answers before the next step.' $true -Kind 'ask'
Assert-Case 'RO pe partea ta' 'Runda de intrebari e pe partea ta; nu pornesc migrarea pana nu raspunzi.' $true -Kind 'ask'
Assert-Case 'RO astept raspunsul' 'Am pus intrebarile in mesajul de mai sus. Astept raspunsul tau ca sa continui.' $true -Kind 'ask'
# Regression: the installed Local consumer reads nested output only.
foreach ($message in @(
    'Am contextul exact. Inserez cele două teste între testul ecranului live și cel al răspunsului non-JSON.',
    'Erori reale în fișierele mele. Le repar: import tipizat al modulelor .mjs și tipul instructions.',
    'Am găsit cauza probabilă. Repar întâi erorile de tip, apoi testez hook-ul direct.'
)) {
    Assert-Case 'screenshot announced action' $message $true
    $result = Invoke-Hook @{ hook_event_name = 'Stop'; assistant_response = $message } | ConvertFrom-Json
    if ($result.hookSpecificOutput.decision -eq 'block' -and $result.hookSpecificOutput.reason -and $result.hookSpecificOutput.hookEventName -eq 'Stop') { $script:Pass++ }
    else { $script:Fail++; Write-Host 'FAIL current Local output contract' }
}
Assert-Case 'completed Romanian report' 'Am reparat importurile și am rulat testele. Toate cele 14 teste trec.' $false
# A subagent's ending returns to its parent as a tool result, and VS Code sends
# the PARENT's transcript (and todo list) with SubagentStop: never block it.
$subagentTranscript = New-Transcript -Todos $openList -Ending 'Inserez cele două teste.'
foreach ($subagentPayload in @(
        @{ hook_event_name = 'SubagentStop'; agent_id = 'child-1'; assistant_response = 'Inserez cele două teste.' },
        @{ hook_event_name = 'SubagentStop'; stop_hook_active = $false; session_id = "sub-$([guid]::NewGuid())"
            agent_id = 'call_x'; agent_type = 'Explore'; transcript_path = $subagentTranscript }
    )) {
    $out = Invoke-Hook $subagentPayload
    if (-not "$out".Trim()) { $script:Pass++ } else { $script:Fail++; Write-Host "FAIL SubagentStop must never block (got: $out)" }
}
Remove-Item -LiteralPath $subagentTranscript -Force -EA SilentlyContinue

# Local sets stop_hook_active=true after one recovery. Bound no-progress
# retries, but successful tools and a new user request re-arm the guard.
$sid = "progress-$([guid]::NewGuid())"
$p = New-Transcript -Ending 'Inserez cele două teste.'
$results = 1..5 | ForEach-Object {
    $o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = ($_ -gt 1); session_id = $sid; transcript_path = $p }
    if ("$o" -match '"decision":"block"') { 'block' } else { 'yield' }
}
if (($results -join ',') -eq 'block,block,block,yield,yield') { $script:Pass++ } else { $script:Fail++; Write-Host "FAIL Local recursion guard: $results" }
Add-TranscriptEvents $p @(@{ type = 'tool.execution_complete'; data = @{ toolCallId = 'real-progress'; success = $true } })
$o = Invoke-Hook @{ hook_event_name = 'Stop'; stop_hook_active = $true; session_id = $sid; transcript_path = $p } | ConvertFrom-Json
if ($o.hookSpecificOutput.decision -eq 'block') { $script:Pass++ } else { $script:Fail++; Write-Host 'FAIL progress reset' }
foreach ($path in @($p, (Join-Path $HOME ".codai/stop-state/$sid.txt"), (Join-Path $HOME ".codai/stop-state/$sid.txt.progress"))) { Remove-Item -LiteralPath $path -Force -EA SilentlyContinue }
foreach ($testSessionId in ($script:TestSessionIds | Select-Object -Unique)) {
    foreach ($suffix in @('.txt', '.txt.progress')) {
        Remove-Item -LiteralPath (Join-Path $HOME ".codai/stop-state/$testSessionId$suffix") -Force -EA SilentlyContinue
    }
}
# --- temp-root cleanup (stop-suite litter fix) ---
# Both %TEMP% roots this suite makes are removed, and the variable it overrode is put back. This file
# runs inside EVERY land gate and EVERY agentq install gate: leaving them behind put 1 115
# codai-stop-state-test-* and 1 115 stoptest-* directories in %TEMP% in 48 h (measured 2026-11-26).
Remove-Item -LiteralPath (Join-Path ([IO.Path]::GetTempPath()) "codai-stop-state-test-$PID") -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path ([IO.Path]::GetTempPath()) "stoptest-$PID") -Recurse -Force -ErrorAction SilentlyContinue
if ($script:PreviousStopStateDir) { $env:CODAI_STOP_STATE_DIR = $script:PreviousStopStateDir } else { Remove-Item Env:CODAI_STOP_STATE_DIR -ErrorAction SilentlyContinue }

Write-Host "
== a closure claim while the message still names open work (user 2026-12-01) ==" -ForegroundColor Cyan
# The 25 endings measured over the newest 250 transcripts that declared the goal done while
# naming open work. VERBATIM from the transcripts: the previous classifier ALLOWED every one
# of them (kind none), which is exactly what the user reported twice.
Assert-Case 'REAL leak 1 - closure claim + open work named' @'
Obiectivul este complet și verificat (output mai sus: `RISKY(flashes)=0`, toate cadencele citite înapoi corect): fereastra `cmd` reparată (`cad1b01`), consolidarea 312→262 + cadence retunate, guardul nou `task actions hidden` (`65547ce`), reducerile #5 aplicate, idea #4 rezolvată (0 task-uri proprii dezactivate).

Orice lucru nou poate începe într-un chat nou.
'@ $true -Kind 'closure'
Assert-Case 'REAL leak 2 - closure claim + open work named' @'
Todos are all green; the work is finished. One fact is still open: `ci` on the landed sha `ff1b61b7` is **`completed / success`**, while `e2e` was still `in_progress` (note: sibling e2e runs on main were `cancelled` by `concurrency: cancel-in-progress`, so it may end that way rather than red).

Watcher job `20261128-184210-978f` (log `.copilot-tmp/ci-watch2.log`) is polling to a 12-minute deadline and a bounded wait is attached — I'll report the e2e conclusion as soon as it lands. Nothing else is outstanding: `origin/main` = `ff1b61b7` carries the widened gate, the T462 inventory doc, the T465 row and T462 → `done`, all proven by content; ledger cleared; slot clean.
'@ $true -Kind 'closure'
Assert-Case 'REAL leak 3 - closure claim + open work named' @'
I'm **continuing here** — not handing off. The land is queued (its pre-gate waits on the cap-1 `verify:brivio`, currently held 9.9 m by a sibling's pre-gate; `gate:machine` is saturated by 3 sibling pre-gates). I have a bounded wait running on the land job and will run the content proof as soon as it completes.

Nothing independent is left to do while it queues: the two fixes, their tests (mutation-proven), the full worker suite, the publish, the byte-level blob proof of the published artifact, and the memory/handoff/index are all done. The only remaining steps are gate-green + content-proof-on-dev, both of which require the land to finish. I'm waiting it out in this turn.
'@ $true -Kind 'closure'
Assert-Case 'closure + different scope + prompt is the legitimate handoff' @'
Obiectivul cerut e incheiat si verificat.
Ce ramane (K2-030, alt subiect) nu tine de acest chat.
```text
Goal: K2-030 spend).
```
'@ $false
Assert-Case 'closure + open work + prompt but NO scope framing is still an escape' @'
Obiectivul e incheiat.
Ce ramane: port the six screens.
```text
Goal: port the screens.
```
'@ $true -Kind 'closure'
Write-Host "PASS $script:Pass   FAIL $script:Fail" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $(if ($script:Fail) { 1 } else { 0 })
