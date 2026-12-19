<#
.SYNOPSIS
  Stop hook: refuse a turn that ends by asking permission, or by naming work
  it should have done.

.DESCRIPTION
  Measured 2026-09-03 by replaying this hook over every turn ending in the
  local VS Code transcripts: 483 endings were followed by the user typing a
  bare "continua" / "Continue". The previous version blocked 113 (23.4%).

  Two root causes, both invisible by reading the code:
    1. The "legitimate reason to stop" list matched TOPICS, not situations.
       Working on a security tracker means every report says "secret",
       "credentials", "blocker" -- 22% of wasted endings were exempted on a
       bare topic mention.
    2. "Needs your decision" was treated as a reason to stop. It is the
       opposite: askQuestions answers within the same turn.

  The classification lives in lib/StopClassifier.psm1 so it can be measured
  (measure-stop-coverage.ps1) and unit-tested (test-no-permission-stop.ps1)
  instead of assumed.

  Forcing another turn requires EXACTLY ONE JSON object on stdout at exit 0.
  Exit 2 on Stop is only a warning per GitHub's hooks reference, so stderr is
  kept purely as a fallback for harnesses using that convention.
#>
$ErrorActionPreference = 'Stop'

# Hook payloads are UTF-8 JSON. Legacy Console.In inherits the ANSI/OEM
# codepage and can retain a BOM from redirected Windows PowerShell writers.
# 2026-12-01 (owner ticket 2026-12-01T00:47Z): when hook-stop.ps1 runs this hook IN-PROCESS,
# stdin is already consumed by the multiplexer, which passes the payload through CODAI_HOOK_PAYLOAD.
# The stdin read stays the fallback for the registered standalone path, so this hook still works
# exactly as before when invoked on its own.
$rawPayload = if ($env:CODAI_HOOK_PAYLOAD) { $env:CODAI_HOOK_PAYLOAD } else {
    $inputReader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false, $true), $true)
    try { $inputReader.ReadToEnd() } finally { $inputReader.Dispose() }
}
try { $payload = $rawPayload.TrimStart([char]0xFEFF) | ConvertFrom-Json }
catch { exit 0 }

# Never block a subagent. Its ending returns to the parent as a tool result, so
# it cannot leave the user waiting, and the parent's own Stop is still checked.
# VS Code sends the PARENT's session_id and transcript_path with SubagentStop,
# so subagents were told to work the parent's todo list. Measured 2026-11-20:
# 99 of 213 subagents blocked (333 blocks, up to 23 on one; 197 from the
# parent's todos), adding p50 18 min / p90 2.75 h before each one returned.
if ($payload.hook_event_name -eq 'SubagentStop') { exit 0 }

# 2026-11-30: loading the classifier must not be able to take the hook down.
# LIVE INCIDENT: one dangling comma in lib\StopClassifier.psm1 (PowerShell has NO
# trailing comma in an array literal) made Import-Module throw, so EVERY turn in
# EVERY session ended with the hook erroring -- the user saw "stop hook error:
# ParserError: Missing expression after ','" and the whole family was dead until the
# file was fixed by hand. The suite now parses the module before anything else, but
# the route that produced this was a DIRECT edit to the installed copy, which no test
# can see. So the hook fails OPEN and leaves a durable marker: allowing one turn is
# recoverable, breaking every turn is not. One file, appended per event, in the state
# dir the weekly report reads.
try { Import-Module (Join-Path $PSScriptRoot 'lib\StopClassifier.psm1') -Force }
catch {
    $loadError = "$($_.Exception.Message)"
    try {
        $errDir = if ($env:CODAI_STOP_STATE_DIR) { $env:CODAI_STOP_STATE_DIR } else { Join-Path $HOME '.codai\stop-state' }
        New-Item -ItemType Directory -Force -Path $errDir | Out-Null
        [IO.File]::AppendAllText((Join-Path $errDir 'classifier-load-error.txt'), ("{0}`tps{1}`t{2}`r`n" -f (Get-Date).ToString('s'), $PSVersionTable.PSVersion.ToString(), $loadError))
    }
    catch { }
    [Console]::Error.WriteLine("stop-hook: StopClassifier.psm1 failed to load - failing open: $loadError")
    # FAIL-OPEN SENTINEL: the mutation harness anchors here (allow the turn).
    exit 0
}

# Without a transcript, honour the harness recursion flag. Local supplies a
# transcript and sets this flag after the FIRST forced continuation; its
# bounded, progress-aware disk counter below permits recovery across tools.
if ($payload.PSObject.Properties.Name -contains 'stop_hook_active' -and
    $payload.stop_hook_active -eq $true -and (-not $payload.transcript_path -or -not $payload.session_id)) { exit 0 }

# Earlier VS Code builds never set it. Measured 2026-09-03 across 18 hook logs:
# stop_hook_active was false 188 times and true zero times. So the guard above
# was ineffective there. Keep a bounded no-progress counter so we can
# recover more than once while bounding repeated blocks, per session, on disk.
#
# Without this, a turn the classifier cannot satisfy is blocked forever: the
# agent rewrites its ending, gets blocked again, and the session neither
# continues nor stops. That is the freeze.
$sessionId = if ($payload.PSObject.Properties.Name -contains 'session_id') { "$($payload.session_id)" } else { '' }
$sessionId = $sessionId -replace '[^A-Za-z0-9._-]', '_'
# 2026-11-29: honour CODAI_STOP_STATE_DIR. BOTH suites set it and their comments
# claim the hook exposes it -- it did not, so every run wrote real files into the
# LIVE state dir (found live: test-812b7161-….txt, probe-stophook-closure.txt).
# That is also the most likely cause of the run-A-passes/run-B-fails coin flip the
# suite documents below.
$stateDir = if ($env:CODAI_STOP_STATE_DIR) { $env:CODAI_STOP_STATE_DIR } else { Join-Path $HOME '.codai\stop-state' }
$stateFile = if ($sessionId) { Join-Path $stateDir "$sessionId.txt" } else { $null }
$MaxConsecutiveBlocks = 3

function Get-BlockStreak {
    if (-not $stateFile -or -not (Test-Path $stateFile)) { return 0 }
    # A streak older than 20 minutes is a new stretch of work, not a loop.
    if (((Get-Date) - (Get-Item $stateFile).LastWriteTime).TotalMinutes -gt 20) { return 0 }
    $v = 0; [void][int]::TryParse(([string](Get-Content $stateFile -Raw)).Trim(), [ref]$v); $v
}
function Set-BlockStreak([int]$n) {
    if (-not $stateFile) { return }
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    Set-Content $stateFile -Value $n -Encoding ascii
}

function Write-StopBlock([string]$reason) {
    # Current Local reads only hookSpecificOutput; top-level fields retain
    # compatibility with CLI harnesses. Exactly one JSON document on stdout.
    # 2026-12-04 fix: do NOT repeat $reason in a top-level field as well -- with both
    # present the Local harness surfaced the SAME text twice to the user (seen on every
    # research-latch block). Keep `decision` at top level for older CLI harnesses, but
    # carry the reason exactly once.
    @{ decision = 'block'; hookSpecificOutput = @{
        hookEventName = 'Stop'; decision = 'block'; reason = $reason
    } } | ConvertTo-Json -Compress -Depth 5 | Write-Output
}

# 2026-11-29 (user request): the runaway guard yielded SILENTLY, so "the hook gave
# up" was indistinguishable from "the hook approved it". One JSON line per yield,
# so a report can count them; best-effort only -- a logging failure must never
# change a Stop verdict.
function Write-YieldNote([string]$Why, [string]$Kind, [int]$Streak) {
    if (-not $sessionId) { return }
    try {
        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
        $tail = if ($text.Length -gt 200) { $text.Substring($text.Length - 200) } else { $text }
        $line = [pscustomobject]@{
            ts      = (Get-Date).ToUniversalTime().ToString('o')
            session = $sessionId
            why     = $Why
            kind    = $Kind
            streak  = $Streak
            tail    = $tail
        } | ConvertTo-Json -Compress
        Add-Content -Path (Join-Path $stateDir 'yielded.jsonl') -Value $line -Encoding utf8
    }
    catch { }
}

# 2026-12-01 (A4, owner): one line per BLOCK, so a weekly report can say which kinds
# actually fire and which only look plausible. Paired with yielded.jsonl below. Best
# effort only -- a logging failure must never change a Stop verdict.
function Write-BlockNote([string]$Kind, [string]$Pattern, [int]$Streak) {
    if (-not $sessionId) { return }
    try {
        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
        $tail = if ($text.Length -gt 200) { $text.Substring($text.Length - 200) } else { $text }
        $line = [pscustomobject]@{
            ts      = (Get-Date).ToUniversalTime().ToString('o')
            session = $sessionId
            kind    = $Kind
            pattern = $Pattern
            streak  = $Streak
            tail    = $tail
        } | ConvertTo-Json -Compress
        Add-Content -Path (Join-Path $stateDir 'blocked.jsonl') -Value $line -Encoding utf8
    }
    catch { }
}

# Find the assistant text across the possible field spellings.
$text = ''
foreach ($p in 'assistant_response', 'response', 'lastMessage', 'message') {
    if ($payload.PSObject.Properties.Name -contains $p -and $payload.$p) {
        $text = "$($payload.$p)"; break
    }
}

# Did this turn surface a decision properly? Read it from the transcript's
# tool events rather than from the prose, so a turn that merely mentions the
# tool by name is not exempted.
$usedAsk = $false
$askAnsweredIdle = $false
$toolCalls = -1

# Unfinished todos, read from the transcript. This is the only OBJECTIVE
# signal available: every other check reads prose and guesses. If the agent's
# own todo list still has items that are not completed, the turn is not
# finished -- no wording can argue otherwise.
#
# Observed shape (verified 2026-09-03): tool.execution_* events carry
# data.toolName = 'manage_todo_list' and data.arguments.todoList = an array of
# { id, title, status } with status in completed|in-progress|not-started.
$openTodos = @()

function Get-TodoDeclaration($Event) {
    if ($Event.type -notlike 'tool.execution*' -or "$($Event.data.toolName)$($Event.data.name)" -notmatch 'manage_todo_list') { return $null }
    $arguments = $Event.data.arguments
    if ($arguments -is [string]) {
        try { $arguments = $arguments | ConvertFrom-Json } catch { return $null }
    }
    if ($null -eq $arguments -or $arguments.PSObject.Properties.Name -notcontains 'todoList') { return $null }
    # An explicit empty list clears prior todos. A completion event without
    # arguments must not hide its corresponding declaration.
    return [pscustomobject]@{ Open = @($arguments.todoList | Where-Object { $_.status -and $_.status -ne 'completed' }) }
}

function Get-LatestTranscriptTodos([string]$Path, [object[]]$Recent) {
    for ($index = $Recent.Count - 1; $index -ge 0; $index--) {
        $declaration = Get-TodoDeclaration $Recent[$index]
        if ($null -ne $declaration) { return $declaration }
    }
    # A plan can predate thousands of events. Stream old lines through a cheap
    # name filter; deserialize only actual todo declarations, not large tool
    # results or every historical message. Retain only the last declaration.
    $latest = $null
    # ConvertFrom-Json -Depth is unavailable in Windows PowerShell 5.1.
    $jsonOptions = @{}
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('Depth')) { $jsonOptions.Depth = 100 }
    # The transcript can be gone by now: VS Code may truncate or rotate it, and
    # measured 2026-11-24 a concurrent test run deleted the file between this
    # hook's Test-Path and this read. The old code let the constructor throw,
    # so the hook exited 1 with no JSON -- a Stop hook that crashes is noise in
    # the log and a turn that neither continues nor stops. No transcript means
    # no evidence, not a failed turn: fall back to the prose checks.
    try { $reader = [IO.StreamReader]::new($Path, [Text.Encoding]::UTF8, $true, 1048576) }
    catch { return $null }
    try {
        while ($null -ne ($rawLine = $reader.ReadLine())) {
            if (-not $rawLine.Contains('manage_todo_list') -or $rawLine -notmatch '"(?:toolName|name)"\s*:\s*"[^"]*manage_todo_list[^"]*"') { continue }
            try { $event = $rawLine | ConvertFrom-Json @jsonOptions } catch { continue }
            $declaration = Get-TodoDeclaration $event
            if ($null -ne $declaration) { $latest = $declaration }
        }
    }
    finally { $reader.Dispose() }
    return $latest
}


# VS Code sends ONLY transcript_path -- its payload is timestamp,
# hook_event_name, session_id, transcript_path, tool_name, tool_input,
# tool_use_id, cwd. No response field at all.
if ($payload.PSObject.Properties.Name -contains 'transcript_path' -and
    $payload.transcript_path -and (Test-Path $payload.transcript_path)) {

    $lines = Get-Content $payload.transcript_path -Tail 80 -Encoding utf8 -ErrorAction SilentlyContinue |
        ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } |
        Where-Object { $_ }

    # A new user request or successful tool execution is progress. The old
    # session-wide counter otherwise stayed exhausted after three early stops.
    # Repeated promises without actions still yield after three blocks.
    if ($stateFile) {
        $userEvent = $lines | Where-Object { $_.type -eq 'user.message' } | Select-Object -Last 1
        $toolEvent = $lines | Where-Object { $_.type -eq 'tool.execution_complete' -and $_.data.success -eq $true } | Select-Object -Last 1
        # -InputObject preserves [null,null]; pipeline enumeration drops both
        # nulls and would pass a null string to SHA256.GetBytes.
        $identity = ConvertTo-Json -InputObject @($userEvent, $toolEvent) -Compress -Depth 30 -WarningAction SilentlyContinue
        $hasher = [Security.Cryptography.SHA256]::Create()
        try { $fingerprint = [BitConverter]::ToString($hasher.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))) }
        finally { $hasher.Dispose() }
        $progressFile = "$stateFile.progress"
        [string]$previous = if (Test-Path $progressFile) { Get-Content $progressFile -Raw } else { '' }
        if ($previous.Trim() -ne $fingerprint.Trim()) {
            Set-BlockStreak 0
            Set-Content $progressFile -Value $fingerprint -Encoding utf8
        }
    }

    # VS Code writes TYPED EVENTS, not role/content messages:
    # {type,data,id,timestamp,parentId} with types assistant.message,
    # assistant.turn_start/turn_end, tool.execution_start/complete,
    # user.message, session.start. Reply text is data.content on
    # assistant.message. Looking for role=assistant found nothing, which is why
    # 35 Stop invocations once logged "no output" and blocked nothing.
    if (-not $text) {
        $last = $lines | Where-Object { $_.type -eq 'assistant.message' } | Select-Object -Last 1
        if ($last) {
            $c = $last.data.content
            $text = if ($c -is [string]) { $c }
            else { ($c | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_.text) { $_.text } }) -join "`n" }
        }
    }

    # Only tool calls since the last user message count -- an askQuestions from
    # an earlier turn must not exempt this one.
    $sinceUser = @()
    foreach ($l in $lines) {
        if ($l.type -eq 'user.message') { $sinceUser = @() } else { $sinceUser += $l }
    }
    foreach ($l in $sinceUser) {
        if ($l.type -like 'tool.execution*' -and "$($l.data.name)$($l.data.toolName)" -match 'askQuestions') {
            $usedAsk = $true; break
        }
    }
    # 2026-12-19 (owner decision): an askQuestions round the user ANSWERED, after which no tool
    # started, turns a DONE ending into a hand-back of his choice (classifier kind 'act'). The
    # completion event carries only toolCallId + success, so the ask is recognised by the id of
    # its start event; a dismissed round (success=false) is no answer. A host that writes no
    # completion events falls back to the start event.
    $askIds = @{}; $askLast = -1
    for ($i = 0; $i -lt $sinceUser.Count; $i++) {
        $l = $sinceUser[$i]
        if ($l.type -eq 'tool.execution_start' -and "$($l.data.name)$($l.data.toolName)" -match 'askQuestions') {
            $askIds["$($l.data.toolCallId)"] = $true; $askLast = $i
        }
        elseif ($l.type -eq 'tool.execution_complete' -and $askIds.ContainsKey("$($l.data.toolCallId)")) {
            if ($l.data.success -eq $false) { $askLast = -1 } else { $askLast = $i }
        }
    }
    if ($askLast -ge 0) {
        $askAnsweredIdle = (@($sinceUser | Select-Object -Skip ($askLast + 1) | Where-Object { $_.type -eq 'tool.execution_start' }).Count -eq 0)
    }
    # 2026-12-05 closing contract: a turn that did real work (>= 3 tool calls) must end
    # with a status line; a question answered from a lookup or two does not need one.
    $toolCalls = @($sinceUser | Where-Object { $_.type -eq 'tool.execution_start' }).Count

    $todoState = Get-LatestTranscriptTodos -Path $payload.transcript_path -Recent @($lines)
    if ($null -ne $todoState) { $openTodos = @($todoState.Open) }

    # Claude Code / Copilot CLI style, kept as a fallback.
    if (-not $text) {
        $last = $lines | Where-Object { $_.role -eq 'assistant' } | Select-Object -Last 1
        if ($last) {
            $text = if ($last.content -is [string]) { $last.content }
            else { ($last.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n" }
        }
    }
}

if (-not $text) { exit 0 }

# 2026-12-04 (owner request, rules ticket 2026-12-04T02:36Z): the continuous-RESEARCH latch.
# While it is armed, a turn may NOT end with a summary -- the hook forces another turn and says
# so. This is an explicit owner request, so it deliberately BYPASSES the runaway counter below;
# its only bounds are the expiry stamped in the latch file and a plain -Clear
# (hooks\research-continue.ps1 -Clear). It never fires for a subagent (bailed out above).
try {
    $rcLib = Join-Path $PSScriptRoot 'lib\ResearchContinue.ps1'
    if (Test-Path $rcLib) {
        . $rcLib
        $rcLatch = Get-ResearchContinueLatch
        # 2026-12-05 (owner-ticked, idea d): the latch is no longer machine-global. It fires only
        # when the turn's cwd is inside the roots it was armed for (default: the research tree), so
        # arming the research loop no longer forces EVERY chat on the machine to keep going.
        $rcCwd = ''
        if ($payload.PSObject.Properties.Name -contains 'cwd') { $rcCwd = "$($payload.cwd)" }
        if ($rcLatch -and (Test-ResearchContinueApplies -Cwd $rcCwd -Latch $rcLatch)) {
            $rcReason = "CONTINUE THE RESEARCH LOOP. The continuous-research latch is ARMED " +
                "(owner request; expiring $($rcLatch.expires)): do NOT end the turn with a summary, a hand-off or a question. " +
                "Take the NEXT problem from research/problems.jsonl, attack it honestly, record what you learned in " +
                "research/notes/<date>-<slug>.md, regenerate the atlas (node scripts/research-atlas.mjs --check), tell the other " +
                "agents anything useful (agentq ask/note), and go straight on to the problem after that. " +
                "This block bypasses the usual runaway guard ON PURPOSE. Clear the latch with " +
                "-NoProfile -File `"$HOME\.copilot\hooks\research-continue.ps1`" -Clear `"<why>`" ONLY when the registry is genuinely " +
                "exhausted or the owner says stop."
            if ($rcLatch.reason) { $rcReason += " Latch reason on record: $($rcLatch.reason)" }
            try { Write-BlockNote -Kind 'research-continue' -Pattern 'latch' -Streak 0 } catch { }
            # 2026-12-04 fix: do NOT also write the reason to stderr -- Write-StopBlock emits the
            # one JSON document the harness reads, and a second channel surfaced the same text twice
            # to the user ("CONTINUE THE RESEARCH LOOP..." appeared duplicated on every block).
            Write-StopBlock $rcReason
            exit 0
        }
    }
}
catch { }

# The open-todo count goes INTO the classifier: a wait stop with open todos is
# Kind 'wait' (Block) and must get the wait-specific reason below, not the
# generic todo message.
#
# 2026-12-01 (A2): the repo the turn runs in. The classifier reads that repo's
# open trackers ONLY when the ending claims closure and names nothing itself
# (the unified index is ~10.9 MB), so a done-claim in a repo that still has open
# rows is blocked and asked to name them or ship the prompt -- the user's own
# request ("daca mai sunt trackere ramase in repo, sa imi ofere promptul corect").
$repoRoot = ''
if ($payload.PSObject.Properties.Name -contains 'cwd' -and $payload.cwd) { $repoRoot = "$($payload.cwd)" }
$verdict = Test-TurnEndsBadly -Text $text -UsedAskQuestions:$usedAsk -OpenTodoCount $openTodos.Count -RepoRoot $repoRoot -ToolCallCount $toolCalls -AskAnsweredIdle:$askAnsweredIdle

# An open todo overrides a "clean-looking" ending. This is the case the user
# reported: the agent writes a tidy summary while its own list still shows
# items in-progress, and the session stalls waiting for "continua".
if (-not $verdict.Block -and $verdict.Kind -ne 'legit' -and $openTodos.Count -gt 0 -and -not $usedAsk) {
    # Must respect the SAME runaway counter as everything else. An unbounded
    # todo block would re-create exactly the freeze this file exists to avoid:
    # a stale list the agent cannot satisfy would trap the session forever.
    $s = Get-BlockStreak
    if ($s -ge $MaxConsecutiveBlocks) {
        Set-BlockStreak $MaxConsecutiveBlocks
        Write-YieldNote -Why 'todo-override' -Kind 'todo' -Streak $s
        [Console]::Error.WriteLine("Stop hook: yielding after $s blocks; $($openTodos.Count) todo(s) still open.")
        exit 0
    }
    Set-BlockStreak ($s + 1)
    Write-BlockNote -Kind 'todo' -Pattern "todos:$($openTodos.Count)" -Streak ($s + 1)

    $names = ($openTodos | Select-Object -First 4 | ForEach-Object { "- $($_.title) [$($_.status)]" }) -join "`n"
    $more = if ($openTodos.Count -gt 4) { "`n- ... and $($openTodos.Count - 4) more" } else { '' }
    $reason = "Your own todo list still has $($openTodos.Count) item(s) that are not completed:`n$names$more`n`n" +
    "Go to the next one and keep working. Do not end the turn, do not summarise progress, " +
    "and do not ask which to do next - the order is already in the list. Mark each item " +
    "completed as you finish it. If an item is genuinely impossible, mark it and state the " +
    "blocker as a fact; if it needs a decision, call askQuestions, which answers inside this " +
    "same turn, then carry on."
    [Console]::Error.WriteLine($reason)
    Write-StopBlock $reason
    exit 0
}

if (-not $verdict.Block) {
    # A clean ending resets the streak: the agent got there in the end.
    Set-BlockStreak 0
    exit 0
}

$streak = Get-BlockStreak
if ($streak -ge $MaxConsecutiveBlocks) {
    # Blocking again would loop. Yield and let the user see the ending rather
    # than freeze the session.
    #
    # Do NOT reset to 0 here: that re-arms instantly and produces a
    # block,block,block,yield,block sawtooth, which traps the user just as
    # effectively. Keep the streak parked above the limit so every subsequent
    # ending yields too; only a CLEAN ending (or 20 minutes of quiet) clears
    # it. That is the signal the agent actually recovered.
    Set-BlockStreak $MaxConsecutiveBlocks
    Write-YieldNote -Why 'classifier' -Kind $verdict.Kind -Streak $streak
    [Console]::Error.WriteLine(
        "Stop hook: $streak consecutive blocks in this session - yielding to avoid a loop. " +
        "The last ending still looks unfinished; say so plainly to the user.")
    exit 0
}
Set-BlockStreak ($streak + 1)
Write-BlockNote -Kind $verdict.Kind -Pattern $verdict.Pattern -Streak ($streak + 1)

$reason = Get-StopBlockReason -Kind $verdict.Kind
if ($verdict.Kind -eq 'wait' -and $openTodos.Count -gt 0) {
    $reason += "`n`nOpen todos you can work on while the job runs:`n" +
    (($openTodos | Select-Object -First 4 | ForEach-Object { "- $($_.title) [$($_.status)]" }) -join "`n")
}

[Console]::Error.WriteLine($reason)
Write-StopBlock $reason
exit 0
