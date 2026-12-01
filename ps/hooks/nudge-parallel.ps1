<#
.SYNOPSIS
  Stop hook: nudge when a turn did wide work serially, or left a ripple open.

.DESCRIPTION
  Rules alone do not change behaviour when the behaviour is invisible. Browser
  tools sat at 1.3% usage for months after being made available; parallel
  subagent dispatch is at 0.76%. So these two get a deterministic check at the
  end of a turn instead of another paragraph nobody reads.

  Fires only on turns that clearly did broad work, so a small edit is never
  interrupted. Exit 2 sends the note to the MODEL, which then acts on it in the
  same turn rather than costing the user a round trip.

  VERIFIED BROKEN 2026-09-03: this only read lastAssistantMessage /
  assistantResponse / response / message, none of which VS Code sends -- its
  Stop payload carries transcript_path and nothing else. So $text was always
  empty and the hook exited at line 23 on every one of its invocations. It
  also used exit 2, which GitHub's hooks reference documents as only a WARNING
  on Stop; forcing a turn needs one JSON object on stdout at exit 0.
#>
$ErrorActionPreference = 'SilentlyContinue'

# 2026-12-01 (owner ticket 2026-12-01T00:47Z): when hook-stop.ps1 runs this hook IN-PROCESS,
# stdin is already consumed by the multiplexer, which passes the payload through CODAI_HOOK_PAYLOAD.
# The stdin read stays the fallback for the registered standalone path, so this hook still works
# exactly as before when invoked on its own.
$rawPayload = if ($env:CODAI_HOOK_PAYLOAD) { $env:CODAI_HOOK_PAYLOAD } else { ([Console]::In.ReadToEnd()) }
try { $payload = $rawPayload | ConvertFrom-Json } catch { exit 0 }

if ($payload.PSObject.Properties.Name -contains 'stop_hook_active' -and
    $payload.stop_hook_active -eq $true) { exit 0 }

$text = ''
foreach ($p in 'lastAssistantMessage', 'assistantResponse', 'assistant_response', 'response', 'message') {
  if ($payload.PSObject.Properties.Name -contains $p -and $payload.$p) { $text = "$($payload.$p)"; break }
}

# Tool calls made since the last user message. Prose cannot tell you how many
# distinct files a turn edited or whether it dispatched subagents; the
# transcript can. Measured 2026-09-03 over 60 VS Code transcripts: of 818
# turns that edited 3+ files, only 12.1% used a subagent -- while 17.5% of
# ALL turns did. So the tool is known and used, just not for the case it
# helps most: implementing across many files.
$editedFiles = @()
$subagentCalls = 0
$readOnly = 0

# VS Code: typed JSONL events, reply text on data.content of assistant.message.
if (-not $text -and $payload.PSObject.Properties.Name -contains 'transcript_path' -and
    $payload.transcript_path -and (Test-Path $payload.transcript_path)) {
  $lines = Get-Content $payload.transcript_path -Tail 60 -Encoding utf8 -EA SilentlyContinue |
    ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }
  $last = $lines | Where-Object { $_.type -eq 'assistant.message' } | Select-Object -Last 1
  if ($last) {
    $c = $last.data.content
    $text = if ($c -is [string]) { $c }
    else { ($c | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_.text) { $_.text } }) -join "`n" }
  }
}

if ($payload.PSObject.Properties.Name -contains 'transcript_path' -and
    $payload.transcript_path -and (Test-Path $payload.transcript_path)) {
  $all = Get-Content $payload.transcript_path -Tail 400 -Encoding utf8 -EA SilentlyContinue |
    ForEach-Object { try { $_ | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }
  $since = @()
  foreach ($l in $all) { if ($l.type -eq 'user.message') { $since = @() } else { $since += $l } }

  foreach ($l in $since) {
    if ($l.type -ne 'tool.execution_start') { continue }
    $n = "$($l.data.toolName)$($l.data.name)"
    if ($n -match 'runSubagent|subagent') { $subagentCalls++; continue }
    if ($n -match 'read_file|grep_search|file_search|list_dir') { $readOnly++; continue }
    if ($n -match 'apply_patch|replace_string_in_file|multi_replace|create_file|edit_notebook') {
      $a = $l.data.arguments
      $paths = @()
      if ($a.filePath) { $paths += "$($a.filePath)" }
      if ($a.replacements) { $paths += @($a.replacements | ForEach-Object { "$($_.filePath)" }) }
      if ($a.input) { $paths += @([regex]::Matches("$($a.input)", '\*\*\* (?:Update|Add|Delete) File: (.+)') |
          ForEach-Object { $_.Groups[1].Value.Trim() }) }
      foreach ($p in $paths) { if ($p) { $editedFiles += $p } }
    }
  }
  $editedFiles = @($editedFiles | Select-Object -Unique)
}

# --- per-turn working-state snapshot (detached, throttled) -------------------
# wip-snapshot.ps1 captures this clone's uncommitted state into refs/backup/
# snapshot/... so a brand-new UNTRACKED file cannot vanish when git-autosync
# fast-forwards a shared clone (incident 2026-11-25: a just-written docs/design
# file was captured nowhere). It is triggered from HERE, per turn, exactly as
# both wip-snapshot.ps1 and test-wip-snapshot.ps1 document -- but DETACHED: the
# snapshotter takes seconds and this hook has a 15s budget, so it must never be
# waited on. Throttled to once per 3 minutes (the scheduled task
# codai-shared-clone-snapshot covers the rest). test-wip-snapshot.ps1 sets
# CODAI_NO_SNAPSHOT=1 so its own run cannot recurse into the snapshotter.
if (-not $env:CODAI_NO_SNAPSHOT) {
  try {
    $stamp = Join-Path $HOME '.codai\wip-snapshot-stop.stamp'
    $due = $true
    if (Test-Path $stamp) { $due = ((Get-Date) - (Get-Item $stamp).LastWriteTime).TotalSeconds -gt 180 }
    if ($due) {
      $snap = Join-Path $PSScriptRoot 'wip-snapshot.ps1'
      if (Test-Path $snap) {
        $top = "$(git rev-parse --show-toplevel 2>$null)".Trim()
        if ($LASTEXITCODE -eq 0 -and $top) {
          New-Item -ItemType Directory -Force -Path (Split-Path $stamp) | Out-Null
          [IO.File]::WriteAllText($stamp, (Get-Date).ToString('o'))
          # Detached and fully redirected: a child that inherits this hook's
          # stdout pipe makes VS Code wait for the pipe to close, not the
          # process (the 2026-10-12 check-ripple freeze). hidden-run.vbs starts
          # it with no console; Start-Process -WindowStyle Hidden is the fallback.
          $vbs = 'E:\gh\vmui\scripts\hidden-run.vbs'
          if (Test-Path $vbs) {
            Start-Process -FilePath wscript.exe -ArgumentList "`"$vbs`"", 'pwsh', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$snap`"", '-Repo', "`"$top`"", '-Quiet' -WindowStyle Hidden | Out-Null
          }
          else {
            Start-Process -WindowStyle Hidden -FilePath pwsh -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $snap, '-Repo', $top, '-Quiet' | Out-Null
          }
        }
      }
    }
  }
  catch { }
}
if (-not $text) { exit 0 }

$notes = @()

# --- 1. ripple: did a public surface change without its dependents? ---------
# Gate on edits FIRST: check-ripple costs ~1.1s (Start-Job runspace + a second
# pwsh + git), and a turn that edited nothing cannot have an unpropagated
# ripple. Measured 2026-09-06: Stop hooks averaged 1338ms, nearly all of it
# here, on every report/answer/command turn.
$repo = $null
if ($editedFiles.Count -eq 0) { $repo = $null }
else {
try {
  $top = git rev-parse --show-toplevel 2>$null
  if ($LASTEXITCODE -eq 0) { $repo = $top.Replace('/', '\') }
} catch { }
}

if ($repo) {
  $checker = Join-Path $env:USERPROFILE '.copilot\hooks\check-ripple.ps1'
  if (Test-Path $checker) {
    # HARD TIME BUDGET. This hook has a 15s timeout, and on 2026-09-03
    # check-ripple took **70 SECONDS** on vmui (a recursive disk walk over
    # node_modules). VS Code kills a hook that overruns, and the turn ends
    # neither continuing nor stopping -- the "freeze" the user reported.
    # A late nudge is worthless; a frozen session is harmful. Give it 6s.
    # 2026-10-12: a Start-Job here left the job host + check-ripple pwsh alive after the budget
    # (Remove-Job does not kill grandchildren). They inherited VS Code's stdout pipe, and VS Code
    # waits for the pipe to CLOSE, not for the process: one Stop took 147 s on a 15 s timeout.
    # Direct child + taskkill /T on overrun releases the pipe at once. (PS 5.1: no Kill($true).)
    $res = $null
    $p = $null
    # HARD BUDGET, and a hard reap. A bounded WaitForExit is not enough on its
    # own: a grandchild that inherits the redirected pipes keeps them open, so
    # the old unbounded `$p.WaitForExit()` followed by the blocking `$so.Result`
    # waited for that grandchild, not for the child -- measured 2026-11-26 at
    # 13.8 s of the hook's 15 s budget. Drain the child's own output with a
    # bounded wait instead of a blocking .Result, and keep the budget at 2.5 s
    # (check-ripple is ~1.1 s on codai; a 70 s vmui walk is still cut long
    # before the hook would be killed).
    try {
      $psi = New-Object System.Diagnostics.ProcessStartInfo
      $psi.FileName = 'pwsh'
      $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Root "{1}" -Files "{2}"' -f $checker, $repo, (@($editedFiles) -join ',')
      $psi.UseShellExecute = $false
      $psi.RedirectStandardOutput = $true
      $psi.RedirectStandardError = $true
      $psi.RedirectStandardInput = $true
      $psi.CreateNoWindow = $true
      $p = [System.Diagnostics.Process]::Start($psi)
      $p.StandardInput.Close()
      $so = $p.StandardOutput.ReadToEndAsync(); $se = $p.StandardError.ReadToEndAsync()
      if ($p.WaitForExit(2500)) {
        $null = $so.Wait(500); $null = $se.Wait(500)
        $o = if ($so.IsCompleted) { $so.Result } else { '' }
        $e = if ($se.IsCompleted) { $se.Result } else { '' }
        $res = [pscustomobject]@{ Out = ($o + $e); Code = $p.ExitCode }
      }
      else {
        & taskkill.exe /T /F /PID $p.Id *> $null
      }
      $p.Dispose()
    } catch { $res = $null }

    $out = if ($res) { $res.Out } else { '' }
    $code = if ($res) { $res.Code } else { 0 }

    if ($code -eq 1) {
      # Only nag if the turn did not already discuss the ripple.
      if ($text -notmatch 'SDK|CLI|MCP|locale|adjacent|ripple|not needed|nu e nevoie') {
        $notes += "Adjacent surfaces look unpropagated. Update them, or state why each does not apply -- do not end silently.`n$out"
      }
    }
  }
}

# --- 2. parallelism: wide serial work that should have been split -----------
$usedSub = $text -match 'runSubagent|subagent'
# Signals that the turn spanned many independent units.
$fileHits = [regex]::Matches($text, '(?m)`[\w./\\-]+\.(ts|tsx|js|jsx|py|rs|go|sql|md|json)`').Count
$wide = $text -match '\b(each of the|all (five|four|three|six|\d+)|across (the )?(surfaces|packages|apps)|one per|every (surface|package|locale))\b'

# Prefer the measured signal; fall back to prose when there is no transcript.
$usedSub = $usedSub -or ($subagentCalls -gt 0)
$distinct = $editedFiles.Count

if (-not $usedSub -and $distinct -ge 5) {
  # Group by directory: files in the same folder usually share state, files
  # spread across packages/apps almost never do.
  $dirs = @($editedFiles | ForEach-Object { Split-Path $_ -Parent } | Select-Object -Unique)
  $notes += "You edited $distinct distinct files across $($dirs.Count) directories in ONE turn, serially, without dispatching a single subagent. " +
  "Measured across 60 transcripts here: turns that edit 3+ files use a subagent only 12% of the time, while 17.5% of all turns do -- so the tool is known and simply not used for the case it helps most. " +
  "For the REMAINING work in this task, split it: one subagent per independent file, package or surface, all dispatched in ONE tool block. Independent means they do not edit the same file and neither needs the other's output. " +
  "Give each a self-contained prompt (exact goal, paths, what to return, and that it must WRITE code, not just research). Ignore this only if the edits were genuinely sequential or all touched one file."
}
elseif (-not $usedSub -and ($fileHits -ge 12 -or $wide)) {
  $notes += "This turn touched many independent units serially. When pieces do not share state, dispatch subagents for them in ONE tool block -- three 4-minute subagents cost 4 minutes together and 12 in sequence. If they were genuinely sequential or shared a file, ignore this."
}

# --- 3. announced fan-out vs delivered fan-out ------------------------------
# Owner report 2026-11-24 (screenshot): the agent wrote "trei la subagenti ...
# unul per idee" and the turn ended having dispatched ONE. Nothing compared the
# announcement with the transcript, so the promise cost nothing -- and on this
# client the promise was not even keepable by asking again. Verified in the
# bundled prompt of VS Code Copilot Chat 1.148.0-insider
# (extensions/copilot/dist/extension.js):
#   "Don't call <execution_subagent> multiple times in parallel. Invoke one
#    execution subagent and wait for its response before running the next
#    command."   and the same sentence for run_in_terminal.
# CORRECTED 2026-11-25 (owner report: agents stopped batching after this text
# shipped). The sentence names `execution_subagent` -- the BUILT-IN execution
# tool (`agentName:"execution"` in the same bundle), NOT an ordinary subagent.
# Re-verified in the bundle: the two serial rules are `run_in_terminal` and
# `execution_subagent`; `runSubagent` (what `researcher`, `Codwen Apps`, `Deep
# Build` and every other agent here are invoked with) carries NO batch limit.
# The old wording here said "an execution fan-out has to run inside ONE call",
# which the model generalised to "subagents cannot be batched" and then said out
# loud ("secvential - clientul VS Code interzice subagentii in paralel"), which
# is what silently serialised the fan-outs. So: ALWAYS push for the batch.
# The claim is usually a PREAMBLE written before the tool calls ("trei la
# subagenti, unul per idee" appeared ABOVE the calls in the owner's screenshot),
# not the closing message -- and $text is only the closing message. Counting the
# claim and the dispatch over DIFFERENT windows is how the real case slipped
# through. Use the same one the dispatch count uses.
$claimText = $text
if ($since) {
  $msgs = @($since | Where-Object { $_.type -eq 'assistant.message' })
  if ($msgs) {
    $claimText = ($msgs | ForEach-Object {
        $c = $_.data.content
        if ($c -is [string]) { $c }
        else { ($c | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_.text) { $_.text } }) -join "`n" }
      }) -join "`n"
  }
}
# Fold Romanian diacritics by code point (ASCII-only source: a .ps1 read as
# ANSI would mangle literal 'a-breve'/'i-circumflex' and match nothing).
$fold = $claimText.ToLowerInvariant() `
  -replace [string][char]0x0103, 'a' -replace [string][char]0x00e2, 'a' `
  -replace [string][char]0x00ee, 'i' -replace [string][char]0x00ed, 'i' `
  -replace [string][char]0x0219, 's' -replace [string][char]0x015f, 's' `
  -replace [string][char]0x021b, 't' -replace [string][char]0x0163, 't'

$numWords = @{
  'two' = 2; 'three' = 3; 'four' = 4; 'five' = 5; 'six' = 6
  'doi' = 2; 'trei' = 3; 'patru' = 4; 'cinci' = 5; 'sase' = 6
}
$promised = 0
# The quantifier token is restricted to digits or a known numeral on purpose:
# with a generic `[a-z0-9]+` the engine binds the FIRST word before the gap
# ("split this into 3 subagents" matched `into`, not `3`) and the digit is
# consumed, so the count was silently lost (caught by the suite).
# The target is the SUBAGENT word only. Including the generic `fire/threads`
# made the owner's own phrasing a false positive: "patru fire. Le impart --
# trei la subagenti" matched BOTH (`patru fire` and `trei ... subagenti`) and
# the max won, so a turn that dispatched the three it promised was told it
# owed four. A split announced without the word subagent is simply not
# counted -- a missed nudge is cheaper than a wrong one.
foreach ($m in [regex]::Matches($fold, '\b(\d{1,2}|two|three|four|five|six|doi|trei|patru|cinci|sase)\b[^\n]{0,18}?sub-?agen')) {
  $tok = $m.Groups[1].Value
  $n = 0
  if ($tok -match '^\d+$') { $n = [int]$tok } elseif ($numWords.ContainsKey($tok)) { $n = $numWords[$tok] }
  if ($n -ge 2 -and $n -le 12 -and $n -gt $promised) { $promised = $n }
}

if ($promised -ge 2 -and $subagentCalls -lt $promised) {
  $notes += "You ANNOUNCED $promised parallel subagents and dispatched $subagentCalls. Do one of these before ending:" +
  "`n  - dispatch them NOW, all calls in ONE tool block. This client forbids parallel calls for exactly TWO tools -- 'run_in_terminal' and the built-in 'execution_subagent' -- and for nothing else. 'runSubagent' (researcher, Codwen Apps, Deep Build, Code Reviewer, any agent in the picker) has NO batch restriction, so 'I have to run them one at a time' is a FALSE claim about this client;" +
  "`n  - the only case that needs ONE call is work that is literally one command: then put the whole batch inside a single shell command (N background jobs) instead of N subagents;" +
  "`n  - then correct the announcement in your final message: an announced fan-out that did not happen is a false statement about your own turn."
}

# --- 4. the degradation case: ONE subagent on a wide turn --------------------
# Owner report 2026-11-24, second round: the failure is not only "announced a
# fan-out and did not dispatch it" (branch 3). It is DEGRADATION inside one
# session -- delegation is batched early and then, after some time, the work
# goes to ONE subagent at a time while the turn is still wide. Branch 3 cannot
# see it (a silent turn promises nothing, $promised stays 0) and branch 2 cannot
# either ($usedSub is true), so nothing ever compared the WIDTH of the turn with
# the number of hands it used. Bar is deliberately narrow (4+ distinct files)
# and the note is phrased so a genuinely sequential turn can say so.
if ($subagentCalls -eq 1 -and $distinct -ge 4) {
  # Session precedent, read as plain text: a regex on the raw lines answers the
  # only question asked here -- did an EARLIER turn in this session already
  # dispatch a batch? Segments are the regions between user messages. The window
  # is 1000 lines, not 3000: on a 67 MB transcript Get-Content -Tail 3000 took
  # ~2.9 s (two JSONL lines can be a megabyte each) against a 15 s hook budget.
  $batchTurns = 0
  $batchedDispatches = 0
  if ($payload.transcript_path -and (Test-Path $payload.transcript_path)) {
    try {
      $raw = Get-Content $payload.transcript_path -Tail 1000 -Encoding utf8 -EA SilentlyContinue
      $seg = 0
      $hits = @{}
      foreach ($line in @($raw)) {
        if ($line -match '"type":"user\.message"') { $seg++; continue }
        if ($line -match 'runSubagent') { $hits[$seg] = 1 + [int]($hits[$seg]) }
      }
      foreach ($k in @($hits.Keys)) {
        if ($hits[$k] -ge 2) { $batchTurns++; $batchedDispatches += $hits[$k] }
      }
    }
    catch { }
  }
  $precedent = if ($batchTurns -ge 1) {
    "Session evidence: $batchTurns earlier turn(s) in THIS session dispatched $batchedDispatches subagents in one block -- the pattern is known and it worked; this turn used ONE hand for $distinct files."
  }
  else { "This turn used ONE subagent for $distinct files." }
  $notes += "$precedent Before ending, do one of these:" +
  "`n  - independent pieces still open (research OR edits): dispatch them NOW in ONE tool block, one subagent per independent file/package/surface. The serial rules on this client cover only 'run_in_terminal' and the built-in 'execution_subagent'; 'runSubagent' has no batch limit, so using ONE hand per message was a choice, not a limit -- the fan-out is expected;" +
  "`n  - if the pieces genuinely share a file or each needs the previous result, say so in the final message instead of leaving it implied;" +
  "`n  - or say plainly that the work was one unit and needed no split."
}

if (-not $notes.Count) { exit 0 }

$reason = $notes -join "`n`n"
[Console]::Error.WriteLine($reason)
@{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress | Write-Output
exit 0
