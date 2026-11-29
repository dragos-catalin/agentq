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
Import-Module $lib -Force

$base = "$env:APPDATA\Code - Insiders\User\workspaceStorage"
$cutoff = (Get-Date).AddDays(-$Days)
$files = Get-ChildItem $base -Recurse -Directory -Filter transcripts -EA SilentlyContinue |
    ForEach-Object { Get-ChildItem $_.FullName -File -Filter *.jsonl -EA SilentlyContinue } |
    Where-Object { $_.LastWriteTime -gt $cutoff } |
    Sort-Object LastWriteTime -Descending | Select-Object -First $MaxFiles

$nudgeRe = '^\s*(continu(a|ă|ati|ați|am)?|continue|go|gata|da|ok|okay|done|next|mai departe|reia|try again|retry|inca|încă|vn|hai)\b'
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
    $lastText = ''; $lastAsk = $false; $sawAsk = $false
    try {
        foreach ($line in [IO.File]::ReadLines($f.FullName)) {
            if ($line.Length -lt 24) { continue }
            if ($line -match '"type":"user\.message"') {
                try { $u = $line | ConvertFrom-Json } catch { continue }
                $ut = TextOf $u.data.content
                if ($lastText) {
                    $total++
                    $v = Test-TurnEndsBadly -Text $lastText -UsedAskQuestions:$lastAsk -OpenTodoCount 0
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
                $sawAsk = $false
                continue
            }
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
        Where-Object { $_ -and $_.ts -and ([datetime]$_.ts).ToLocalTime() -gt $cutoff })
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
[void]$sb.AppendLine("endings pointing at a NEW CHAT with no prompt: **$handoffNoPrompt** (blocked $handoffCaught / allowed-with-closure $handoffAllowed; of the blocked, $promptAsPath had the prompt only as a PATH)")
[void]$sb.AppendLine()
if ($missedRows.Count -gt 0) {
    [void]$sb.AppendLine('## Missed endings (the next fix lives here)')
    foreach ($r in ($missedRows | Select-Object -First 15)) {
        [void]$sb.AppendLine("- [$($r.kind)] user said '$($r.user)' :: ...$($r.tail)")
    }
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
