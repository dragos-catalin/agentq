<#
.SYNOPSIS
  Weekly report: which turn endings the user had to resume BY HAND.

.WHY THIS EXISTS
  The Stop hook was fixed twice on 2026-11-29 (fenced-prompt camouflage, then the
  handoff branch consulting only one list). Both were found only because the user
  NOTICED the chat stopping. This report makes the next class visible without the
  user having to notice: it replays the classifier over the last N days of
  transcripts and counts endings that were followed by a resume word.

  It is a MEASUREMENT, not a gate: it changes nothing and exits 0 even when the
  picture is bad. Delivery is a report file + one `agentq note` (both need no
  credentials) plus an email when the Brivio channel env is configured
  (CODAI_STOP_REPORT_TO + BRIVIO_JMAP_URL + BRIVIO_JMAP_TOKEN) -- the repo-wide
  rule that an integration no-ops cleanly without its secrets.

.NOTES
  Run: pwsh -NoProfile -File stop-miss-report-task.ps1 [-Days 7] [-Quiet]
  Registered weekly by install-stop-miss-report-task.ps1.
#>
[CmdletBinding()]
param([int]$Days = 7, [int]$MaxFiles = 400, [switch]$Quiet)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

$lib = Join-Path $env:USERPROFILE '.copilot\hooks\lib\StopClassifier.psm1'
if (-not (Test-Path $lib)) { throw "classifier not found: $lib" }
# 2026-11-30: a module that does not PARSE cannot be measured at all, and a weekly
# report that dies with a stack trace is worse than no report. Say it in one line,
# leave an agentq note, and fail the scheduled task so it is visible outside the log.
$parseT = $null; $parseE = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($lib, [ref]$parseT, [ref]$parseE)
if (@($parseE).Count -gt 0) {
    $errs = (@($parseE) | ForEach-Object { "L$($_.Extent.StartLineNumber)C$($_.Extent.StartColumnNumber) $($_.Message)" }) -join '; '
    $msg = "stop-miss report: $lib DOES NOT PARSE ($(@($parseE).Count) error(s)) - the Stop hook is failing open: $errs"
    Write-Host $msg -ForegroundColor Red
    try { & pwsh -NoProfile -File "$env:USERPROFILE\.copilot\bin\agentq.ps1" note -Message $msg 2>&1 | Out-Null } catch { }
    exit 1
}
Import-Module $lib -Force

$base = "$env:APPDATA\Code - Insiders\User\workspaceStorage"
$cutoff = (Get-Date).AddDays(-$Days)
$files = Get-ChildItem $base -Recurse -Directory -Filter transcripts -EA SilentlyContinue |
    ForEach-Object { Get-ChildItem $_.FullName -File -Filter *.jsonl -EA SilentlyContinue } |
    Where-Object { $_.LastWriteTime -gt $cutoff } |
    Sort-Object LastWriteTime -Descending | Select-Object -First $MaxFiles

# 2026-12-05: "try again"/"retry" are the client's retry button after a model/network error,
# not a resume of an ending the hook should have blocked -- counting them inflated "missed".
$nudgeRe = '^\s*(continu(a|ă|ati|ați|am)?|continue|go|gata|da|ok|okay|done|next|mai departe|reia|inca|încă|vn|hai)\b'
function TextOf([object]$c) {
    if ($null -eq $c) { return '' }
    if ($c -is [string]) { return $c }
    return (($c | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_.text) { $_.text } }) -join "`n")
}

$total = 0; $nudged = 0; $blocked = 0; $missed = 0; $kinds = @{}
# 2026-11-30 (user): endings that point him at a NEW CHAT without shipping the prompt.
# "prompt" = it blocks for exactly that; "allowed" = the ending also claimed the goal done.
$handoffNoPrompt = 0; $handoffCaught = 0; $handoffAllowed = 0; $promptAsPath = 0
$missedRows = New-Object System.Collections.Generic.List[object]

foreach ($f in $files) {
    $lastText = ''; $lastAsk = $false; $sawAsk = $false; $toolCalls = 0
    try {
        foreach ($line in [IO.File]::ReadLines($f.FullName)) {
            if ($line.Length -lt 24) { continue }
            if ($line -match '"type":"user\.message"') {
                try { $u = $line | ConvertFrom-Json } catch { continue }
                $ut = TextOf $u.data.content
                if ($lastText) {
                    $total++
                    # Pass the turn's tool-call count so the replay exercises the status-line
                    # contract exactly as the live hook does.
                    $v = Test-TurnEndsBadly -Text $lastText -UsedAskQuestions:$lastAsk -OpenTodoCount 0 -ToolCallCount $toolCalls
                    if (-not $kinds.ContainsKey($v.Kind)) { $kinds[$v.Kind] = 0 }
                    $kinds[$v.Kind]++
                    $isNudge = ($ut.Trim().Length -le 80) -and ($ut -match $nudgeRe)
                    $sig = Get-StopSignals -Text $lastText
                    if ($sig.HasHandoff -and -not $sig.HasPrompt) {
                        $handoffNoPrompt++
                        if ($v.Block) { $handoffCaught++ } else { $handoffAllowed++ }
                        if ($sig.PromptAsPath) { $promptAsPath++ }
                    }
                    if ($isNudge) {
                        $nudged++
                        if ($v.Block) { $blocked++ }
                        else {
                            $missed++
                            $t = $sig.ProseTail
                            $missedRows.Add([pscustomobject]@{
                                file = $f.Name.Substring(0, 8)
                                kind = $v.Kind
                                user = (($ut -replace '\s+', ' ')).Substring(0, [Math]::Min(40, (($ut -replace '\s+', ' ')).Length))
                                tail = ($t.Substring([Math]::Max(0, $t.Length - 200)) -replace '\s+', ' ')
                            })
                        }
                    }
                    $lastText = ''
                }
                $sawAsk = $false; $toolCalls = 0
                continue
            }
            if ($line -match '"type":"tool\.execution_start"') { $toolCalls++ }
            if ($line -match '"type":"assistant\.message"') {
                try { $a = $line | ConvertFrom-Json } catch { continue }
                $lastText = TextOf $a.data.content
                $lastAsk = $sawAsk
                continue
            }
            if ($line -match 'askQuestions') { $sawAsk = $true }
        }
    } catch { continue }
}

# The runaway guard's yields: "the hook gave up" used to be indistinguishable
# from "the hook approved it" (the note is written since 2026-11-29).
$yields = @()
$yf = Join-Path $env:USERPROFILE '.codai\stop-state\yielded.jsonl'
if (Test-Path $yf) {
    $yields = @(Get-Content $yf | ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } |
        Where-Object { $t = $null; if ($_ -and $_.ts) { try { $t = [datetime]$_.ts } catch { $t = $null } }; $t -and $t.ToLocalTime() -gt $cutoff })
}

# 2026-11-30: did the hook FAIL OPEN during the window? The hook appends one line per
# failed classifier load (a module that does not parse). A non-empty list here is an
# OUTAGE, not a metric: while it is non-empty, every turn was allowed through with no
# classification at all.
$loadErrors = @()
$loadErrFile = Join-Path $env:USERPROFILE '.codai\stop-state\classifier-load-error.txt'
if (Test-Path $loadErrFile) {
    $loadErrors = @(Get-Content $loadErrFile -EA SilentlyContinue | Where-Object {
            $_.Trim() -and (($_.Split([char]9))[0]) -and ([datetime](($_.Split([char]9))[0]) -gt $cutoff)
        })
}

# 2026-11-30: DRIFT live-vs-repo. When the installed hook tree is AHEAD of the copy versioned in
# the repo, the next install silently REVERTS the fixes -- which is exactly the state after this
# round (three rounds of fixes live, repo not yet synced). Compare with git's own hashing job, never
# by piping a blob through PowerShell. Fail-open: no clone, no line.
$driftRel = @('lib/StopClassifier.psm1', 'no-permission-stop.ps1', 'test-no-permission-stop.ps1', 'session-start.ps1', 'session-audit.ps1', 'test-hook-hygiene.ps1')
$drift = @()
$driftRepo = 'E:\gh\codai'
if (Test-Path (Join-Path $driftRepo '.git')) {
    foreach ($rel in $driftRel) {
        $live = Join-Path $env:USERPROFILE ('.copilot/hooks/' + $rel)
        if (-not (Test-Path -LiteralPath $live)) { continue }
        $repoRel = 'scripts/ops/vscode-hooks/' + $rel
        $h1 = (& git -C $driftRepo hash-object --path $repoRel -- $live 2>$null)
        $h2 = (& git -C $driftRepo rev-parse "origin/main:$repoRel" 2>$null)
        if ($h1 -and $h2 -and ($h1.Trim() -ne $h2.Trim())) { $drift += $rel }
    }
}

$rate = if ($nudged -gt 0) { [Math]::Round(100.0 * $blocked / $nudged, 0) } else { $null }
$stamp = Get-Date -Format 'yyyy-MM-dd'
$dir = Join-Path $env:USERPROFILE '.codai\reports'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$out = Join-Path $dir "stop-miss-$stamp.md"

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine("# Stop-hook miss report - $stamp (last $Days day(s))")
[void]$sb.AppendLine()
[void]$sb.AppendLine("transcripts scanned: $($files.Count)   turn endings: $total")
[void]$sb.AppendLine("endings followed by a resume word: **$nudged**")
[void]$sb.AppendLine("  blocked by the hook: $blocked" + $(if ($null -ne $rate) { "  ($rate%)" } else { '' }))
[void]$sb.AppendLine("  MISSED (allowed anyway): **$missed**   <-- each line here is a turn the user had to push")
[void]$sb.AppendLine("kinds: " + (($kinds.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '))
[void]$sb.AppendLine("runaway-guard yields in the window: $($yields.Count)")
[void]$sb.AppendLine("classifier LOAD FAILURES in the window: **$($loadErrors.Count)**" + $(if ($loadErrors.Count) { '   <-- the hook failed OPEN: the module was broken, every turn was allowed' } else { '' }))
[void]$sb.AppendLine("hook DRIFT live-vs-repo: **$($drift.Count)**" + $(if ($drift.Count) { '   <-- the installed hooks are ahead of the repo copy; the next install REVERTS them: ' + ($drift -join ', ') } else { '' }))
[void]$sb.AppendLine("endings pointing at a NEW CHAT with no prompt: **$handoffNoPrompt** (blocked $handoffCaught / allowed-with-closure $handoffAllowed; of the blocked, $promptAsPath had the prompt only as a PATH)")
[void]$sb.AppendLine()
if ($missedRows.Count -gt 0) {
    [void]$sb.AppendLine('## Missed endings (the next fix lives here)')
    foreach ($r in ($missedRows | Select-Object -First 15)) {
        [void]$sb.AppendLine("- [$($r.kind)] user said '$($r.user)' :: ...$($r.tail)")
    }
    [void]$sb.AppendLine()
}
if ($loadErrors.Count -gt 0) {
    [void]$sb.AppendLine('## Classifier LOAD FAILURES (the hook failed open)')
    foreach ($le in ($loadErrors | Select-Object -Last 8)) { [void]$sb.AppendLine("- $le") }
    [void]$sb.AppendLine()
}
if ($yields.Count -gt 0) {
    [void]$sb.AppendLine('## Yields (the hook gave up after 3 blocks)')
    foreach ($y in ($yields | Select-Object -Last 8)) { [void]$sb.AppendLine("- $($y.ts) kind=$($y.kind) streak=$($y.streak) :: $($y.tail)") }
    [void]$sb.AppendLine()
}
[void]$sb.AppendLine('If a shape repeats above, add it to StopClassifier.psm1 with a verbatim test in')
[void]$sb.AppendLine('test-no-permission-stop.ps1 and a mutant in test-stop-mutations.ps1 (the house loop).')
[IO.File]::WriteAllText($out, $sb.ToString(), [Text.UTF8Encoding]::new($false))

$summary = "stop-miss report: $missed missed / $nudged nudged ($blocked blocked), yields $($yields.Count) - $out"
if (-not $Quiet) { Write-Host $summary }

# One agentq note: durable, credential-free, and it reaches the next agent and the hub.
try {
    & pwsh -NoProfile -File "$env:USERPROFILE\.copilot\bin\agentq.ps1" note -Message $summary 2>&1 | Out-Null
}
catch { }

# Email, only when the Brivio channel is configured (no secret, no send).
$to = $env:CODAI_STOP_REPORT_TO
$url = $env:BRIVIO_JMAP_URL
$token = $env:BRIVIO_JMAP_TOKEN
if ($to -and $url -and $token) {
    try {
        $body = @{
            using = @('urn:ietf:params:jmap:core', 'urn:ietf:params:jmap:mail')
            methodCalls = @(
                @('Email/set', @{ accountId = 'me'; create = @{ d1 = @{
                    mailboxIds = @{ }; keywords = @{ '$draft' = $true }
                    from = @(@{ email = 'reports@codai.ro' })
                    to = @(@{ email = $to })
                    subject = "Codwen stop-hook miss report - $stamp"
                    bodyValues = @{ b = @{ value = $sb.ToString() } }
                    textBody = @(@{ partId = 'b'; type = 'text/plain' })
                } } }, '0')
            )
        } | ConvertTo-Json -Depth 12 -Compress
        Invoke-RestMethod -Method Post -Uri $url -Headers @{ Authorization = "Bearer $token" } -ContentType 'application/json' -Body $body | Out-Null
        Add-Content $out "`nemail: sent to $to"
    }
    catch { Add-Content $out "`nemail: FAILED - $($_.Exception.Message)" }
}
else { Add-Content $out "`nemail: not configured (set CODAI_STOP_REPORT_TO + BRIVIO_JMAP_URL + BRIVIO_JMAP_TOKEN)" }

exit 0
