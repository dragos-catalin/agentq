<#
.SYNOPSIS
  UserPromptSubmit: when the submitted prompt is a resumed-effort word ("continue", "continua",
  "gata", ...), re-inject the state THIS CHAT recorded -- its own plan record and its own handoff note,
  matched by the chat id the payload carries -- so the turn resumes the work this conversation was
  doing, and NEVER resumes a SIBLING chat's work.

.DESCRIPTION
  Why this exists: when a chat stops and the user types "continue" / "continua" / "try again", nothing
  re-injects where the work had reached. The agent re-derives the next step from the transcript, does
  not re-dispatch its subagents and does not re-attach to in-flight jobs. This hook re-attaches the
  turn to what THIS CHAT recorded under the workspace's
  `memory-tool\memories\repo\handoffs\` directory -- the SAME resolution session-start.ps1 already
  uses to list those notes by title, so there is exactly one way this workspace finds them.

  2026-12-17 (owner report, fixed here): many chats share ONE workspace, and this hook used to inject
  the NEWEST note and the NEWEST plan of the WORKSPACE. With a fleet of parallel chats that is a
  SIBLING chat's work far more often than not, so typing "continue" resumed the turn onto another
  agent's task. Ownership is now decided by the CHAT: the payload carries `session_id`, the VS Code
  chat id (the same id the Stop hook names an auto-handoff after and `agentq status` prints), and a
  plan belongs to this chat when its `sessionId` is this chat's id or an 8+ char prefix of it (the
  `<chat8>` form the plan writers use). Nothing of this chat's own => SILENT.

  Advisory and READ-ONLY. It must never block a prompt and must never inject into an unrelated turn,
  so it prints AT MOST one thing and ONLY when all of these hold:
    - the submitted prompt, trimmed and WHOLE, equals one of the resume words, matched case- and
      diacritic-insensitively. It is an EQUALITY test against the whole prompt, never a substring of a
      longer sentence, so "please continue with the plan" is left alone;
    - this workspace resolves to a memory root AND this chat has something of its own there: a plan
      whose sessionId names this chat, a `*-auto-handoff-<chat8>.md` note, or the note its own plan
      points at.
  Every other case, and every error (empty stdin, malformed JSON, a missing directory, an unreadable
  file), exits 0 with NO output. A resume hook that injects into the wrong turn -- or into a SIBLING
  chat's work -- is worse than none.

  Payload fields are read defensively: the prompt from prompt/userPrompt/user_prompt/message/text, the
  workspace from cwd/cwdPath/workingDirectory/workspace/workspaceFolder (falling back to $PWD). A
  harness that renames a field then degrades to SILENT, never to a wrong injection.

  It ALSO injects the session PLAN when one belongs to THIS CHAT -- the record the resume protocol
  (docs/tracking-and-resume.md, layer "The resume protocol") says a resume must read: goal + doneMeans +
  the next[] steps with their status, written by `node tools/track.mjs plan set ...` into the agentq
  state dir (spec: spec/plan.schema.json, when present). The plan record carries `sessionId`, and the
  payload's `session_id` IS the same chat id: a plan is ours iff its sessionId equals this chat's id,
  or is an 8-or-more-character PREFIX of it (the `<chat8>` form `agentq plan` and the auto-handoff
  filenames use). Among several of our own, newest by updatedAt wins. A plan of ANY other chat -- a
  sibling in the same workspace, a chat of another workspace -- is ignored, however new it is; that is
  the 2026-12-17 incident recorded above. The plan section is omitted (never an error) when no plan of
  ours exists or the file is malformed.

  Output: VS Code / Copilot UserPromptSubmit JSON, hookSpecificOutput.additionalContext. The note is
  bounded to $maxChars characters -- the proposal fixes no bound, and additionalContext is re-sent and
  billed on every later model call, so a whole multi-kilobyte note must not ride along unmetered.

  Registration: the config key is the EDITOR's alias, not the canonical event name. Its alias table
  (read out of workbench.desktop.main.js on 2026-11-28) is
    sessionStart->SessionStart, sessionEnd->SessionEnd,
    userPromptSubmitted->UserPromptSubmit, userPromptTransformed->UserPromptTransformed,
    preToolUse->PreToolUse, postToolUse->PostToolUse, preCompact->PreCompact,
    subagentStart->SubagentStart, agentStop->Stop, subagentStop->SubagentStop,
    errorOccurred->ErrorOccurred
  and the canonical spellings are accepted verbatim too. So the key to register is
  `userPromptSubmitted`: `userPromptSubmit` is NOT a key, is ignored without a diagnostic, and this
  hook would never fire. The payload then carries the CANONICAL name in
  hook_event_name/hookEventName, which is what the guard below compares against.

  PowerShell 5.1 compatible (VS Code invokes hooks as powershell.exe): no ternary, no `??`, no
  `-Parallel`. Source is ASCII only (diacritics are folded by CODE POINT), so no BOM is needed.
#>
$ErrorActionPreference = 'SilentlyContinue'

# 2026-12-16 (owner request): the UserPromptSubmit stage had no measurement either. hook-pre.ps1 logs
# every TOOL CALL to <coord>\hooks\cost-yyyyMMdd.jsonl; this writes the prompt stage to a SIBLING file,
# <coord>\hooks\stage-yyyyMMdd.jsonl -- NOT to cost-*.jsonl: that schema is PreToolUse-specific
# (tool/verb/deny/guardMs/gateMs/gateVia) and agentq-slo / agentq-perf / agentq-prune all key on the
# EXACT name `cost-<date>.jsonl`, so a prompt row stored there would enter computeHookCost as a tool
# CALL and corrupt its ms / p90 / deny statistics. Same coord resolution, same CreateDirectory, same
# UTF-8 no-BOM append and the same 3-try loop as Write-HookCost. Best effort like hook-pre: it can
# never change the injected context nor block a prompt, and AGENTQ_NO_HOOK_COST=1 turns it off.
$hookSw = [Diagnostics.Stopwatch]::StartNew()
$hookStartMs = $null
try {
    # Spawn tax, bounded exactly like hook-pre's fresh-process branch: this process IS the call when a
    # fresh powershell.exe is spawned per prompt, but a stale warm process's uptime would be a lie. An
    # age of 5 minutes or more is not this call, so the field stays null rather than recording it.
    $age = [math]::Round(([DateTime]::Now - [Diagnostics.Process]::GetCurrentProcess().StartTime).TotalMilliseconds)
    if ($age -ge 0 -and $age -lt 300000) { $hookStartMs = $age }
} catch { }
$script:stageSid = ''
function Write-HookStageCost([string]$Kind) {
  if ($env:AGENTQ_NO_HOOK_COST -eq '1') { return }
  try {
    $coord = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
    $dir = Join-Path $coord 'hooks'
    [void][IO.Directory]::CreateDirectory($dir)
    $now = [DateTime]::UtcNow
    $start = if ($null -ne $hookStartMs) { "$hookStartMs" } else { 'null' }
    $line = '{{"ts":"{0}","kind":"{1}","ms":{2},"startMs":{3},"session":"{4}"}}' -f $now.ToString('o'), $Kind, [long]$hookSw.ElapsedMilliseconds, $start, $script:stageSid
    $file = Join-Path $dir ("stage-{0}.jsonl" -f $now.ToString('yyyyMMdd'))
    $enc = New-Object Text.UTF8Encoding $false
    for ($try = 0; $try -lt 3; $try++) {
      try { [IO.File]::AppendAllText($file, $line + "`n", $enc); break } catch { Start-Sleep -Milliseconds 15 }
    }
  } catch { }
}

# Fold Romanian diacritics (plus the two cedilla forms) to ASCII by CODE POINT: a .ps1 read as ANSI
# would mangle literal letters and match nothing. Same set nudge-parallel.ps1 folds, so the two agree.
function ConvertTo-Folded([string]$s) {
  $s = $s.ToLowerInvariant()
  $s = $s -replace [string][char]0x0103, 'a'   # a-breve
  $s = $s -replace [string][char]0x00e2, 'a'   # a-circumflex
  $s = $s -replace [string][char]0x00ee, 'i'   # i-circumflex
  $s = $s -replace [string][char]0x00ed, 'i'   # i-acute
  $s = $s -replace [string][char]0x0219, 's'   # s-comma
  $s = $s -replace [string][char]0x015f, 's'   # s-cedilla
  $s = $s -replace [string][char]0x021b, 't'   # t-comma
  $s = $s -replace [string][char]0x0163, 't'   # t-cedilla
  $s
}

# Resolve THIS workspace's handoff directory exactly the way session-start.ps1 does: find the
# workspaceStorage entry whose workspace.json names this folder, then use that entry's memory-tool
# root. Returns the handoffs directory path (which may not exist) or $null when no entry matches.
function Resolve-HandoffDir([string]$workspace) {
  $appData = $env:APPDATA
  if (-not $appData) { return $null }
  $storeRoot = Join-Path $appData 'Code - Insiders\User\workspaceStorage'
  if (-not [IO.Directory]::Exists($storeRoot)) { return $null }
  # The manifest stores the folder as a file:// URI; compare in the same forward-slash spelling.
  $want = ($workspace -replace '\\', '/').TrimEnd('/')
  foreach ($dir in [IO.Directory]::GetDirectories($storeRoot)) {
    $manifest = Join-Path $dir 'workspace.json'
    if (-not [IO.File]::Exists($manifest)) { continue }
    try { if ((Get-Item -LiteralPath $manifest).Length -gt 65536) { continue } } catch { continue }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $manifest -Raw } catch { continue }
    if ($raw -notmatch '(?i)"folder"\s*:\s*"file:///([^"]+)"') { continue }
    if ([Uri]::UnescapeDataString($Matches[1]).TrimEnd('/') -ieq $want) {
      return (Join-Path $dir 'GitHub.copilot-chat\memory-tool\memories\repo\handoffs')
    }
  }
  return $null
}

# Resolve the agentq state directory EXACTLY as tools/track.mjs does: $env:AGENTQ_HOME, else
# ~/.codai/coord (in track.mjs, `process.env.AGENTQ_HOME || join(homedir(), ".codai", "coord")`). The
# plan records live in <state>/chats/, one <session>.plan.json per chat -- the same files `track plan
# set` writes and `loadAllPlans` reads. Returns the chats directory path (which may not exist).
function Get-PlanChatsDir {
  $state = $env:AGENTQ_HOME
  if (-not $state) {
    # NOT $home: PowerShell variable names are case-insensitive, and $HOME is a read-only automatic
    # variable, so assigning to it throws. Use a distinct name.
    $userHome = $env:USERPROFILE
    if (-not $userHome) { $userHome = $HOME }
    if (-not $userHome) { return $null }
    $state = Join-Path $userHome '.codai\coord'
  }
  return (Join-Path $state 'chats')
}

# Read ONE plan JSON defensively: a malformed, empty or unreadable file is $null, never an error.
function Read-PlanFile([string]$file) {
  try {
    $raw = [IO.File]::ReadAllText($file)
    if (-not $raw) { return $null }
    return ($raw | ConvertFrom-Json)
  } catch { return $null }
}

# The plan record that belongs to THIS CHAT, or $null. Ownership is decided by the CHAT ID the payload
# carries (see the header): a plan is ours iff its sessionId equals this chat's id, or is an 8-or-more
# character PREFIX of it -- the `<chat8>` form the writers produce (`c06efba8.plan.json`, keyed by
# `agentq plan -- set` / tools/track.mjs). A plan of any OTHER chat is IGNORED however new it is:
# with many chats per workspace, "the newest plan of the workspace" was a sibling's plan, which is
# exactly the 2026-12-17 defect. Among several of ours, the newest by updatedAt wins (the file's mtime
# when updatedAt is absent or unparseable). Dependency-free: reads the JSON directly. An empty
# $sessionId returns $null -- no chat identity, no claim of ownership.
function Get-ChatPlan([string]$sessionId) {
  if (-not $sessionId) { return $null }
  $chats = Get-PlanChatsDir
  if (-not $chats) { return $null }
  if (-not [IO.Directory]::Exists($chats)) { return $null }

  $best = $null
  $bestAt = [DateTimeOffset]::MinValue
  foreach ($file in [IO.Directory]::GetFiles($chats)) {
    if (-not $file.EndsWith('.plan.json')) { continue }
    $plan = Read-PlanFile $file
    if (-not $plan) { continue }
    $key = "$($plan.sessionId)"
    # Ours iff the stored key IS this chat's id or a long-enough prefix of it. The 8-char floor keeps
    # a short accidental key ('term-1', a stray 'c') from claiming a chat; a legacy `term-<pid>`
    # window session never matches a uuid, so such plans stay unattributable and are skipped.
    if ($key.Length -lt 8) { continue }
    if (-not $sessionId.StartsWith($key, [StringComparison]::OrdinalIgnoreCase)) { continue }

    $at = [DateTimeOffset]::MinValue
    $known = $false
    if ($plan.updatedAt) {
      $dto = [DateTimeOffset]::MinValue
      if ([DateTimeOffset]::TryParse("$($plan.updatedAt)", [ref]$dto)) { $at = $dto; $known = $true }
    }
    if (-not $known) {
      try { $at = [DateTimeOffset](Get-Item -LiteralPath $file).LastWriteTimeUtc } catch { $at = [DateTimeOffset]::MinValue }
    }
    if ($best -eq $null -or $at -gt $bestAt) { $best = $plan; $bestAt = $at }
  }
  return $best
}

# The text injected for a plan: its goal, its done-means, and every next[] entry with its status, plus
# the handoff path it came from and the session id that names it. Not the roster/jobs/todos -- the
# resume protocol reads goal + next[0..] off the plan, and additionalContext is re-sent and billed on
# every later model call, so the digest is bounded like the note.
function Format-PlanDigest($plan) {
  $lines = New-Object System.Collections.ArrayList
  $sid = "$($plan.sessionId)"
  if ($sid) {
    [void]$lines.Add("Resumed effort. The session plan THIS CHAT recorded (session '$sid') says to resume at:")
  } else {
    [void]$lines.Add("Resumed effort. The session plan this chat recorded says to resume at:")
  }
  if ($plan.goal) { [void]$lines.Add("goal: $($plan.goal)") }
  $done = @()
  if ($plan.doneMeans) { $done = @($plan.doneMeans) }
  if ($done.Count) {
    [void]$lines.Add("done means:")
    foreach ($d in $done) { [void]$lines.Add("  - $d") }
  }
  $next = @()
  if ($plan.next) { $next = @($plan.next) }
  if ($next.Count) {
    [void]$lines.Add("next:")
    foreach ($n in $next) {
      $title = "$($n.title)"
      $status = "$($n.status)"
      if ($status) { [void]$lines.Add("  - $title [$status]") } else { [void]$lines.Add("  - $title") }
    }
  }
  if ($plan.handoffPath) { [void]$lines.Add("handoff: $($plan.handoffPath)") }
  $digest = ($lines -join "`n").TrimEnd()
  $maxPlan = 4000
  if ($digest.Length -gt $maxPlan) { $digest = $digest.Substring(0, $maxPlan) + "`n... (plan truncated)" }
  return $digest
}

try {
  # Read stdin as raw UTF-8 BYTES, not via [Console]::In. Windows PowerShell 5.1 (which VS Code
  # invokes as `powershell.exe`) decodes a REDIRECTED stdin with the console code page, so a UTF-8
  # payload carrying a diacritic ("Continua") arrives mangled and the whole-prompt match would miss
  # the very word this hook exists for. Bytes + an explicit UTF-8 decode are code-page independent.
  $raw = ''
  try {
    $in = [Console]::OpenStandardInput()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 4096
    while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) }
    $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
  } catch { $raw = '' }
  if (-not $raw) { exit 0 }

  $p = $null
  try { $p = $raw | ConvertFrom-Json } catch { exit 0 }
  if (-not $p) { exit 0 }
  if ($p.PSObject.Properties.Name -contains 'session_id') { $script:stageSid = "$($p.session_id)" }

  # Only ever act on our own event; a renamed/different event means do nothing.
  $ev = "$($p.hook_event_name)$($p.hookEventName)"
  if ($ev -and $ev -ne 'UserPromptSubmit') { exit 0 }

  # Fleet-stop delivery (2026-11-30, LATCHED): hand a pending stop to this chat on ANY prompt, before
  # the resume-word gate - a fleet stop must not depend on the user typing "continue", and it must
  # counter a chat that tries to RESUME. Also clears the session's Stop ack so the next turn end is
  # gated once more. This hook is ALREADY registered, so the delivery needs no reload.
  try {
    if (-not $env:CODAI_STOP_STATE_DIR) {
      . (Join-Path $PSScriptRoot 'lib\FleetStop.ps1')
      $fsid = ''
      if ($p.PSObject.Properties.Name -contains 'session_id') { $fsid = "$($p.session_id)" }
      $fleet = Get-FleetStop
      if ($fleet) {
        $fleetNotice = Format-FleetStopNotice $fleet
        if ($fleetNotice) {
          Clear-FleetStopAck -SessionId $fsid -Kind 'stop'
          @{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = $fleetNotice } } |
            ConvertTo-Json -Compress -Depth 5
          exit 0
        }
      }
    }
  } catch { }

  # --- the submitted prompt ---
  $prompt = ''
  foreach ($k in 'prompt', 'userPrompt', 'user_prompt', 'message', 'text') {
    if ($p.PSObject.Properties.Name -contains $k -and $p.$k) { $prompt = "$($p.$k)"; break }
  }
  if (-not $prompt) { exit 0 }

  # Whole-prompt match, not a substring: collapse whitespace runs, then require EQUALITY with one of
  # the resume words. "please continue" therefore does NOT match; "Continua" folds to "continua" and does.
  $norm = ((ConvertTo-Folded $prompt) -replace '\s+', ' ').Trim()
  $resumeWords = @('continua', 'continue', 'try again', 'gata', 'da', 'go', 'done')
  if ($resumeWords -notcontains $norm) { exit 0 }

  # --- which workspace ---
  $cwd = ''
  foreach ($k in 'cwd', 'cwdPath', 'workingDirectory', 'workspace', 'workspaceFolder') {
    if ($p.PSObject.Properties.Name -contains $k -and $p.$k) { $cwd = "$($p.$k)"; break }
  }
  if (-not $cwd) { $cwd = $PWD.Path }

  $handoffDir = Resolve-HandoffDir $cwd
  if (-not $handoffDir) { exit 0 }
  if (-not [IO.Directory]::Exists($handoffDir)) { exit 0 }

  # Ownership is the CHAT from here on (2026-12-17, owner report). The payload's session_id IS the
  # VS Code chat id: capture-handoff.ps1 names its per-chat auto-handoff after the same value, and
  # `agentq plan` keys a plan file by it. With no chat id nothing can be proved ours, so the hook stays
  # SILENT -- it must never fall back to "the workspace's newest", which is the sibling-chat defect
  # this section fixes (a "continue" in one chat resuming another agent's task).
  $sid = ''
  if ($p.PSObject.Properties.Name -contains 'session_id') { $sid = "$($p.session_id)" }
  $sid8 = ''
  if ($sid -match '^[A-Za-z0-9]{8,}') { $sid8 = $sid.Substring(0, 8) }

  # THIS CHAT's plan, injected BEFORE the note: a resume should first read what this chat said it would
  # do next, then the state it recorded. Absent or malformed => an empty section, never an error.
  $planSection = ''
  $chatPlan = $null
  if ($sid) { $chatPlan = Get-ChatPlan $sid }
  if ($chatPlan) {
    $planDigest = Format-PlanDigest $chatPlan
    if ($planDigest) { $planSection = "$planDigest`n`n" }
  }

  # THIS CHAT's note: the file its own plan points at, else its own auto-captured handoff -- the file
  # the Stop hook writes as `*-auto-handoff-<chat8>.md`. No OTHER note is ever injected, however new.
  $noteSection = ''
  $noteFile = $null
  $noteFromPlan = $false
  if ($chatPlan -and "$($chatPlan.handoffPath)") {
    try {
      $hp = [IO.Path]::GetFullPath("$($chatPlan.handoffPath)")
      if ([IO.File]::Exists($hp)) { $noteFile = Get-Item -LiteralPath $hp; $noteFromPlan = $true }
    } catch { }
  }
  if (-not $noteFile -and $sid8) {
    $pat = '-auto-handoff-' + [regex]::Escape($sid8) + '\.md$'
    $owned = @(Get-ChildItem -LiteralPath $handoffDir -File -Filter '*.md' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match $pat } | Sort-Object LastWriteTime -Descending)
    if ($owned.Count) { $noteFile = $owned[0] }
  }
  if ($noteFile) {
    $content = ''
    try { $content = [IO.File]::ReadAllText($noteFile.FullName) } catch { $content = '' }
    if ($content) {
      $maxChars = 8000
      if ($content.Length -gt $maxChars) {
        $content = $content.Substring(0, $maxChars) + "`n... (handoff truncated here; open '$($noteFile.Name)' for the rest)"
      }
      $what = if ($noteFromPlan) { 'the handoff note this chat recorded' } else { "this chat's auto-captured handoff note" }
      $noteSection = "Resumed effort. $what is '$($noteFile.Name)' " +
        "($($noteFile.LastWriteTime.ToString('yyyy-MM-dd'))). Resume from the state recorded there instead of " +
        "re-deriving it:`n`n$content"
    }
  }

  if (-not $planSection -and -not $noteSection) { exit 0 }
  $ctx = $planSection + $noteSection

  @{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = $ctx } } |
    ConvertTo-Json -Compress -Depth 5
  exit 0
} catch {
  exit 0
} finally {
  Write-HookStageCost -Kind 'prompt'
}
