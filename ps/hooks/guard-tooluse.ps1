<#
.SYNOPSIS
  PreToolUse guard: destructive shell commands AND clobbering whole-file writes.

.DESCRIPTION
  Merged from guard-command.ps1 + guard-write.ps1 on 2026-09-06. Both ran on
  EVERY tool call and the hook config has no per-tool filter, so two pwsh
  processes started every time: ~1s of dead latency per tool use, ~250ms x2 of
  it process startup alone. One process halves that.

  Both original logics are kept verbatim; only the plumbing is shared. The
  write half still runs solely for whole-file writes and exits immediately for
  anything else.

  Exit 0 = allow, exit 2 = block with the reason on stderr.
#>
$ErrorActionPreference = 'Stop'

# ---- formatter config taxonomy (lib\FormatterConfig.ps1) -------------------------------------
# Shared with post-create-format.ps1 (PostToolUse), which formats a NEWLY CREATED file with the
# repo's OWN settings. Two copies of a guard are invisible to mutation testing, so there is one.
# FAIL-CLOSED: with the lib unreachable the stub reports "no config" for every tool, so the STRICT
# formatters below are refused instead of silently allowed - a partial install must never re-open
# the 2026-11-18 whole-file rewrite (brivio, 705 lines, another session's uncommitted edits).
# LAZY (2026-12-05): dot-sourcing a lib costs ~13 ms per file per call (measured) and only the
# formatter rule needs it, so the stubs are defined up front and the real lib is dot-sourced at
# script scope just before its first use (inline, since a function would scope the lib to itself).
# A load that fails re-applies the stubs.
$script:FmtLibLoaded = $false
$script:FmtLibTried = $false
$fmtLib = Join-Path $PSScriptRoot 'lib\FormatterConfig.ps1'
# Every lib function the guard calls needs a stub here, or its absence would throw inside a
# $ErrorActionPreference='Stop' script and the refusal would become a silent allow.
$script:FmtStubs = {
  function script:Test-FormatterConfigured { param([string]$start, [string]$stop, [string]$kind) return $false }
  function script:Test-FormatterRepoAllowed { param([string]$repo) return $false }
  function script:Add-FormatterAudit { param([string]$event, [string]$repo, [string]$tool, [string]$detail) }
}
. $script:FmtStubs

# ---- owner command-ticket (lib\CommandTicket.ps1) --------------------------------------------
# The ONE sanctioned override for a HARD destructive command (object-storage delete, destructive
# SQL, force-push): a valid, unexpired owner ticket whose -Match regex matches the exact command.
# FAIL-CLOSED: with the lib unreachable the stub returns $false, so the hard block stands -- losing
# the lib must never turn a hard block into a silent allow.
# LAZY like the formatter lib: loaded only when a HARD rule matched (the one caller).
$script:CtLibLoaded = $false
$script:CtLibTried = $false
$ctLib = Join-Path $PSScriptRoot 'lib\CommandTicket.ps1'
$script:CtStubs = {
  function script:Test-CommandTicketCovers { param([string]$Command, [string]$Reason = '') return $false }
}
. $script:CtStubs
# The lib's first statement is Set-StrictMode -Off, which used to apply to this whole script
# because it was dot-sourced eagerly; keep that scope-wide effect now that loading is lazy.
if (Test-Path -LiteralPath $ctLib) { Set-StrictMode -Off }

try { $payload = [Console]::In.ReadToEnd() | ConvertFrom-Json } catch { Flush-Stderr; exit 0 }
$tool = "$($payload.tool_name)$($payload.toolName)$($payload.tool)$($payload.name)"
# Single source of truth for "this block is HARD" (no agent override). Deny-Exit and the blocked-
# rules loop both read it; keeping one copy means a mutation to the list cannot desync the two.
$script:HardBlockPat = '(?i)Force-push rewrites|git reset --hard destroys|git clean -f deletes|worktree remove --force\S* follows|is a LEASED worktree slot|Recursive (force )?delete|deploy/release from a DIRTY tree|Destructive SQL|DELETE with no WHERE|Object storage delete|Deleting a live codai1 production GPU node|a slot belongs to its lease holder'
# ---- ADR 0020 D1: git's global options, ONE copy for every git rule (2026-12-25) -----------------------
# Every git rule was written `git\s+<sub>`: the subcommand had to follow `git` directly, so `git -C <dir> reset
# --hard origin/main` - the natural form for an agent whose tool calls all run from one fixed cwd - matched none
# of them (only the two stash rules accepted -C, 2026-09). fda77477 reset WS4's freshly leased codai/task-2 with
# exactly that shape (2026-12-25 01:34Z). GitPreG = `git` (or git.exe, possibly closing a quoted path) + any
# global options + the whitespace before the subcommand; a rule appends its subcommand to it.
$script:GitOptsG = '(?:\s+(?:-C\s+(?:"[^"]*"|''[^'']*''|[^\s;|&]+)|-c\s+(?:"[^"]*"|''[^'']*''|[^\s;|&]+)|--git-dir(?:=|\s+)(?:"[^"]*"|''[^'']*''|[^\s;|&]+)|--work-tree(?:=|\s+)(?:"[^"]*"|''[^'']*''|[^\s;|&]+)|--namespace(?:=|\s+)[^\s;|&]+|--no-pager|--paginate|--no-optional-locks|--literal-pathspecs|--no-replace-objects|-P|-p))*'
$script:GitPreG = 'git(?:\.exe)?["'']?' + $script:GitOptsG + '\s+'
# ---- path separators are PLATFORM-specific --------------------------------------------------------
# Every rule in this file compares PATHS, and each comparison normalised with a hard-coded
# `.Replace('/', '\')`. On a Unix host that turns `/work/agentq` into `\work\agentq`, so every Test-Path
# and every segment match against it fails and the rule SILENTLY never fires - measured 2026-12-15 on a
# Linux workspace: `guard format` reported `block=False` for 27 denying cases (and its refusal text showed
# the mock repo as `\tmp\gf-...\cfgless`) while the same payload denied correctly on Windows. Normalise to
# the HOST separator instead. AltDirectorySeparatorChar is '/' on every platform and equals
# DirectorySeparatorChar on Unix, so the Replace below is the identity there and unchanged on Windows.
$script:SepChar = [string][IO.Path]::DirectorySeparatorChar
function Get-GuardNativePath([string]$p) {
  if (-not $p) { return $p }
  $t = ([string]$p).Trim()
  if ($t -match '^(?i)file:') {
    # `file:///C:/x` -> `C:/x` and `file:///work/x` -> `/work/x`: drop the scheme and the authority
    # slashes, but KEEP the one that belongs to the path.
    $t = $t -replace '^(?i)file:[\\/]{2}', ''
    $t = $t -replace '^[\\/](?=[A-Za-z]:[\\/])', ''
  }
  $t.Replace([IO.Path]::AltDirectorySeparatorChar, [IO.Path]::DirectorySeparatorChar)
}
# VS Code reports an exit-2 hook as "NonBlockingError" and RUNS the tool (verified 2026-09-27:
# 21 real blocks executed; a harmless probe string with a destructive pattern ran twice). It only
# honours a JSON PreToolUse decision on stdout with EXIT 0. So every block goes through Deny-Exit:
# VS Code payload (has hook_event_name) -> JSON deny + exit 0; other harnesses -> exit 2 (stderr).
$script:DenyLines = [System.Collections.Generic.List[string]]::new()
$script:RealStderr = [Console]::Error
$script:DenyWriter = [System.IO.StringWriter]::new()
[Console]::SetError([System.IO.TextWriter]::Synchronized($script:DenyWriter))
function Deny-Exit {
  # -HardBlock: this site is an explicit, config-driven refusal (not a heuristic), so the D-40 downgrade
  # to "WARNING (allowed)" must not apply. Added 2026-11-18 for sharedCloneMode=refuse: ADR 0004 §4
  # has always said "the guard denies the edit", but the D-40 soft path silently turned it into an
  # advisory (710 journaled `shared-write` events for codai between 11-12 and 11-18 prove writes
  # went through), which is why the shared clone kept drifting and git-autosync kept refusing.
  # NOTE: the parameter must NOT be named $Hard - PowerShell variable names are case-insensitive, so the
  # local regex assigned to $hard below would overwrite the switch ("Cannot convert the ... value of type
  # System.String to type System.Management.Automation.SwitchParameter", met 2026-11-18).
  param([switch]$HardBlock, [string]$HardBlockNote)
  $text = $script:DenyWriter.ToString().TrimEnd()
  # 2026-10-19 owner decision (axiom D-40): WARN, do not block - except HARD (irreversible) actions.
  # An agent may also state why it proceeds: `axiom-override: <reason>` in explanation/goal/command.
  # deploy from a DIRTY tree stays hard (owner, 2026-10-19): an image built in the shared clone ships
  # other agents' half-finished files under a tag that names content it does not contain (2026-09-22).
  # Destructive SQL and object-storage deletes stay hard too (owner, 2026-10-19): no undo.
  $hard = $script:HardBlockPat
  # A raw `worktree remove` is soft, but a FORCED one follows junctions (irreversible) -> hard.
  if ($cmd -match '\bgit\b[^;|&]*\bworktree\s+remove\b[^;|&]*(--force|-f\b)') { $text += "`n'git worktree remove --force' follows Windows junctions and deletes their targets." }
  if (-not $HardBlock -and $text -notmatch $hard) {
    $ti = $payload.tool_input; if (-not $ti) { $ti = $payload.toolInput }
    $ov = $null
    foreach ($field in @("$($ti.explanation)", "$($ti.goal)", "$cmd")) {
      $m = [regex]::Match($field, '(?i)axiom-override:\s*([^\r\n]{8,300})')
      if ($m.Success) { $ov = $m; break }
    }
    $why = if ($ov) { "OVERRIDE (agent: $($ov.Groups[1].Value.Trim()))" } else { 'WARNING (allowed)' }
    $msg = "$why - $($text -replace 'BLOCKED by', 'flagged by')"
    # The write is allowed, so a stale-script marker for it would wrongly flag the next run.
    if ($path -and $script:DeniedDir -and (Test-Path $script:DeniedDir)) {
      Get-ChildItem $script:DeniedDir -File -EA SilentlyContinue | Where-Object { (Get-Content $_.FullName -Raw -EA SilentlyContinue).Trim() -eq "$path" } | Remove-Item -EA SilentlyContinue
    }
    $script:RealStderr.Write($msg + [Environment]::NewLine)
    if ($payload.PSObject.Properties.Name -contains 'hook_event_name') {
      @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; additionalContext = $msg } } | ConvertTo-Json -Compress -Depth 4 | Write-Output
    }
    exit 0
  }
    $script:RealStderr.Write($text + [Environment]::NewLine)
  if ($payload.PSObject.Properties.Name -contains 'hook_event_name') {
      $note = if ($HardBlockNote) { $HardBlockNote } else { 'irreversible - ask the user' }
      @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = ($text + " (HARD block: $note)") } } |
      ConvertTo-Json -Compress -Depth 4 | Write-Output
    exit 0
  }
  exit 2
}
# Flush captured non-blocking warnings (WARNING lines) on a normal allow path.
function Flush-Stderr {
  $t = $script:DenyWriter.ToString(); if ($t) { $script:RealStderr.Write($t) }
  # Allow path only (Deny-Exit never calls this): surface a non-blocking advisory to the agent.
  # ONE JSON object ALWAYS. The askQuestions closing-step advisory (2026-11-30) rides here beside the
  # shared-clone one: both can fire on the same call, they are different complaints, and emitting two
  # documents would make VS Code parse the first and drop the rest.
  $notes = @()
  if ($script:SharedWarn) { $notes += $script:SharedWarn }
  if ($script:AskWarn) { $notes += $script:AskWarn }
  if ($script:WarnNotes -and @($script:WarnNotes).Count) { $notes += $script:WarnNotes }
  if ($notes.Count -and $payload.PSObject.Properties.Name -contains 'hook_event_name') {
    @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; additionalContext = ($notes -join "`n`n") } } | ConvertTo-Json -Compress -Depth 4 | Write-Output
  }
}

# Physical "blocked" signal (room bulb flash / desk screen). Background so the
# block itself is not delayed; the receiver is vmui on this PC.
# TEMP can be EMPTY, and `Join-Path '' 'x'` THROWS "Cannot bind argument to parameter 'Path' because
# it is an empty string" (measured 2026-11-27). Line 586 below runs on EVERY invocation, so that
# exception killed the guard before it judged anything - and a hook that dies is a hook that ALLOWS
# (exit != 2 = fail-open). The whole formatter rule silently disabled itself; the suite showed it as
# 27 x "got block=False" with TEMP/TMP cleared. Resolve a real temp dir once, here.
function Get-GuardTemp {
  $t = $env:TEMP
  if (-not $t) { $t = $env:TMP }
  if (-not $t) { try { $t = [IO.Path]::GetTempPath() } catch { $t = $null } }
  if (-not $t -or -not "$t".Trim()) { $t = $env:USERPROFILE }
  if (-not $t -or -not "$t".Trim()) { $t = $env:SystemRoot }
  if (-not $t -or -not "$t".Trim()) { $t = (Get-Location).ProviderPath }
  if (-not [IO.Path]::IsPathRooted($t)) { $t = Join-Path (Get-Location).ProviderPath $t }
  return $t
}
function Signal-Blocked([string]$Why) {
  $sid = "$($payload.session_id)"
  $envFile = 'E:\gh\vmui\.private\credentials.env'
  if (-not (Test-Path $envFile)) { return }
  $tmp = Join-Path (Get-GuardTemp) ("copilot-signal-{0}.json" -f [guid]::NewGuid())
  (@{ _m = 'POST'; event = 'blocked'; text = $Why.Substring(0, [Math]::Min(120, $Why.Length)); session = $sid; source = 'guard' } | ConvertTo-Json -Compress) | Set-Content $tmp
  $worker = Join-Path $PSScriptRoot 'lib\copilot-signal-send.ps1'
  Start-Process -WindowStyle Hidden -FilePath pwsh -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $worker, '-Queue', $tmp, '-EnvFile', $envFile -ErrorAction SilentlyContinue | Out-Null
}

# One judge for "this text starts a console program in a new window", shared by the top-level rule
# and the nested round-4 rule (a Start-Process hidden inside another shell's -Command argument).
# Returns $true only when a console executable is the LAUNCHED program (first token or -FilePath) and
# no suppression (-WindowStyle Hidden / -NoNewWindow) appears in the same text. Variables are never
# guessed. Extracted 2026-12-16; the top-level messages stay where they were.
function Test-VisibleConsoleSpawn {
  param([string]$text, [string[]]$names)
  if (-not $text) { return $false }
  if ($text -match "(?i)\bWindowStyle\b\s*[:=]?\s*['`"]?Hidden") { return $false }
  if ($text -match '(?i)\bNoNewWindow\b') { return $false }
  $m = [regex]::Match($text, '(?i)(^|[;&|({]\s*)(start-process|saps|start)\s+([^;|&]{1,300})')
  if (-not $m.Success) { return $false }
  $toks = @($m.Groups[3].Value.Trim() -split '\s+')
  $merged = @()
  for ($i = 0; $i -lt $toks.Count; $i++) {
    $tok = $toks[$i]
    if ($tok.Length -ge 1 -and $tok[0] -eq '"' -and $tok.IndexOf('"', 1) -lt 0) {
      $j = $i + 1
      while ($j -lt $toks.Count -and $toks[$j].IndexOf('"') -lt 0) { $tok += ' ' + $toks[$j]; $j++ }
      if ($j -lt $toks.Count) { $tok += ' ' + $toks[$j]; $i = $j }
    }
    $merged += $tok
  }
  $cand = @()
  if ($merged.Count -ge 1 -and $merged[0] -notmatch '^-') { $cand += $merged[0] }
  for ($i = 0; $i -lt $merged.Count - 1; $i++) {
    if ($merged[$i] -match '^-FilePath$') { $cand += $merged[$i + 1] }
  }
  foreach ($t in $cand) {
    if (-not $t) { continue }
    $leaf = $t.Trim([char]39, [char]34)
    if (-not $leaf -or $leaf[0] -eq '$' -or $leaf[0] -eq '%') { continue }
    $leaf = ($leaf -replace '[\\/]+$', '')
    $seg = @($leaf -split '[\\/]')
    $leaf = $seg[$seg.Count - 1]
    $leaf = $leaf -replace '(?i)\.(exe|cmd)$', ''
    if ($names -contains $leaf.ToLowerInvariant()) { return $true }
  }
  return $false
}

# ---------------------------------------------------------------- commands --
$cmd = ''
# X-01 (2026-10-05): edit tools carry FILE TEXT in tool_input.input/content, not a command.
# Scanning it blocked patches whose context merely mentioned a build/deploy/SQL word
# (CI workflow edits, hook tests, docs) and pushed agents to write files through ad-hoc
# scripts instead -- less safe, not more. Edit payloads skip command rules; the
# whole-file clobber check at the bottom still applies to create_file.
$isEditTool = $tool -match '^(apply_patch|applyPatch|replace_string_in_file|multi_replace_string_in_file|insert_edit_into_file|edit_file|editFile|create_file|createFile|write_file|writeFile|edit_notebook_file|str_replace_editor|Edit|MultiEdit|Write)$'
foreach ($p in 'command', 'input', 'args') {
  if ($payload.PSObject.Properties.Name -contains $p -and $payload.$p) {
    $cmd = "$($payload.$p)"; break
  }
}
# Harnesses disagree on casing and VS Code nests the command one level down.
# Verified 2026-08-31: VS Code sends {"tool_name":...,"tool_input":{"command":...}}
# while this guard only read camelCase `toolInput`, so EVERY destructive-command
# check failed open in VS Code -- 790 invocations, zero blocks. Read both, and
# accept tool_input as either an object or a bare string.
foreach ($container in $payload.tool_input, $payload.toolInput) {
  if ($cmd -or -not $container) { continue }
  if ($container -is [string]) { $cmd = $container; continue }
  foreach ($k in 'command', 'input', 'args', 'commandLine') {
    if ($container.PSObject.Properties.Name -contains $k -and $container.$k) {
      $cmd = "$($container.$k)"; break
    }
  }
}
if ($isEditTool) { $cmd = '' }

# ---- the askQuestions CLOSING STEP (owner 2026-11-30) -----------------------------------------------
# His words: "the format of the agents' askQuestions is not the right final question -- it should give me
# the two options, whether I have anything to add, or finish the work and the ticked ideas and stop after
# that turn, or let me write free text with what else I have".
#
# WHY IT WAS WRONG: the always-on rules prescribe the OPPOSITE shape and were never updated --
#   agent-behavior.md : "a free-form question, always last (... type: 'text', or an option-less question
#                        with allowFreeformInput: true)"
# and so does core.instructions.md ("An askQuestions round ALWAYS ends with a free-form question"). A
# fresh chat reads that, not the memory note, and produces a bare text box.
#
# The product contract is ALREADY right (packages/agent-core/spec/tools-v2.json, ask_user):
#   "Every round ends with a short closing step the user ticks: 'nothing to add / continue' or
#    'finish everything and stop after this turn', plus a free-text box."
# This guard enforces that contract where it can actually be enforced: at the CALL, before the round is
# shown, so the agent can fix it in the same turn.
#
# ADVISORY, never a deny: a badly shaped question still gets an answer, and blocking one would delay the
# work the user is waiting for. Throttled per session because additionalContext is re-sent and billed on
# every later model call.
$script:AskWarn = $null
if ($tool -match '(?i)ask(questions|user|_user)') {
  $askIn = $payload.tool_input; if (-not $askIn) { $askIn = $payload.toolInput }
  $askQs = @()
  if ($askIn) {
    $askQs = @($askIn.questions | Where-Object { $_ })
    # A single-question call arrives flattened: `question` + `options` at the top level.
    if (-not $askQs.Count -and $askIn.question) {
      $askQs = @([pscustomobject]@{ question = "$($askIn.question)"; options = @($askIn.options); allowFreeformInput = $askIn.allowFreeformInput })
    }
  }
  if ($askQs.Count) {
    $askLast = $askQs[$askQs.Count - 1]
    $askOpts = @($askLast.options)
    $askLabels = ($askOpts | ForEach-Object { if ($_ -is [string]) { "$_" } else { "$($_.label)" } }) -join ' | '
    # The discriminator is the STOP option: "nothing to add" alone is a round that can only continue.
    $askHasStop = $askLabels -match '(?i)stop after (this|the) turn|opre[sș]te[- ]te dup[ăa] acest tur|finalizeaz[ăa] (tot|totul)|finish (everything|all)'
    $askFree = -not (($askLast.PSObject.Properties.Name -contains 'allowFreeformInput') -and ($askLast.allowFreeformInput -eq $false))
    $askBad = @()
    if ($askOpts.Count -lt 2) { $askBad += "the closing step has $($askOpts.Count) option(s)" }
    elseif (-not $askHasStop) { $askBad += "no option offers to finish everything and stop after this turn" }
    if (-not $askFree) { $askBad += 'free text is switched off (allowFreeformInput: false)' }
    # An IDEAS step - any multiSelect question in the round - is what the owner TICKS. Spec (his words,
    # 2026-11-30): ONE multiSelect step with 5-12 options, and it must NOT be the closing step, because
    # the checklist is always LAST. The suite is the spec (3 options must be flagged, 6 must not); this
    # branch was missing, so a round with a 3-idea list and a tidy close went unremarked.
    for ($qi = 0; $qi -lt $askQs.Count; $qi++) {
      $aq = $askQs[$qi]
      # StrictMode-safe read: $aq.multiSelect on an object that lacks the key THROWS under StrictMode 3.
      $msProp = $aq.PSObject.Properties['multiSelect']
      if (-not $msProp -or -not $msProp.Value) { continue }
      $msN = @($aq.options).Count
      if ($msN -lt 5 -or $msN -gt 12) { $askBad += "a multiSelect (ideas) step offers $msN option(s) - the spec is 5-12, so he can TICK what he wants instead of retyping it" }
      if ($qi -eq $askQs.Count - 1) { $askBad += 'the round ENDS with the ideas list - the closing checklist must be the LAST question' }
    }
    if ($askBad.Count) {
      # One reminder per session per 10 minutes (the shared-clone advisories are event-driven; this one
      # would otherwise repeat on every round the agent opens).
      $askSid = "$($payload.session_id)"; if (-not $askSid) { $askSid = 'nosession' }
      $askStamp = Join-Path (Get-GuardTemp) ("askwarn-" + ($askSid -replace '[^A-Za-z0-9._-]', '_') + '.stamp')
      $askQuiet = $false
      try {
        if (Test-Path -LiteralPath $askStamp) { $askQuiet = ((Get-Date) - (Get-Item -LiteralPath $askStamp).LastWriteTime).TotalMinutes -lt 10 }
      }
      catch { $askQuiet = $false }
      if (-not $askQuiet) {
        $script:AskWarn = "WARNING (askQuestions closing step): $($askBad -join '; '). Every round must END with a checklist the user TICKS, never a bare text box: option 'Nimic de adaugat - continua' (recommended) and option 'Termina tot ce e bifat si opreste-te dupa acest tur' (NEVER recommended), plus the free-text box he types what else he has into. An option-less or option-single closing question is the shape he complained about on 2026-11-30. Contract: packages/agent-core/spec/tools-v2.json (ask_user). Re-issue the round with that closing step."
        [Console]::Error.WriteLine($script:AskWarn)
        try { [IO.File]::WriteAllText($askStamp, (Get-Date).ToString('s')) } catch { }
      }
    }
  }
}

# ---- slot leases: shared plumbing (ADR 0001) + chat keep-alive (ADR 0009 stage 0, OQ-001) -----------
# Runs BEFORE every early exit of this script, on every tool call, in Windows PowerShell 5.1 (VS Code)
# and PowerShell 7 alike. Never blocks and never fails the call: all of it is best effort.
$script:WtRootG = if ($env:CODAI_WT_ROOT) { $env:CODAI_WT_ROOT } else { 'E:\gh\.wt' }
$script:CoordG = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
$script:LeaseRootG = Join-Path $script:CoordG 'leases'
$script:GL = $null
function Get-GuardLeases {
  if ($null -ne $script:GL) { return $script:GL }
  $out = @()
  foreach ($f in Get-ChildItem $script:LeaseRootG -Recurse -Filter '*.json' -File -EA SilentlyContinue) {
    $j = $null; try { $j = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json } catch { }
    $p = if ($j -and $j.path) { "$($j.path)" } else { Join-Path (Join-Path $script:WtRootG $f.Directory.Name) $f.BaseName }
    $out += [pscustomobject]@{ path = $p.TrimEnd('\'); file = $f.FullName; who = $(if ($j) { "$($j.session) ($($j.leaseId)) '$($j.purpose)'" } else { 'unreadable lease' }); id = $(if ($j) { "$($j.leaseId)" } else { '' }) }
  }
  $script:GL = @($out)
  $script:GL
}
# Does $text name $dir itself or something inside it? ('...\task-1' must not match '...\task-10'.)
function Test-NamesDir([string]$text, [string]$dir) {
  $i = 0
  while ($true) {
    $i = $text.IndexOf($dir, $i, [StringComparison]::OrdinalIgnoreCase)
    if ($i -lt 0) { return $false }
    $e = $i + $dir.Length
    if ($e -ge $text.Length -or $text[$e] -notmatch '[A-Za-z0-9._-]') { return $true }
    $i = $e
  }
}
# Everything in this call that names a path: the command, path-like arguments, apply_patch file headers.
$touchText = "$cmd"
foreach ($container in $payload.tool_input, $payload.toolInput) {
  if (-not $container -or $container -is [string]) { continue }
  foreach ($k in 'filePath', 'path', 'file', 'dirPath', 'cwd') { if ($container.PSObject.Properties.Name -contains $k -and $container.$k) { $touchText += " $($container.$k)" } }
  if ($isEditTool -and $container.PSObject.Properties.Name -contains 'input' -and $container.input) {
    foreach ($m in [regex]::Matches("$($container.input)", '\*\*\* (?:Update|Add|Delete) File: ([^\r\n]+)')) { $touchText += " $($m.Groups[1].Value.Trim())" }
  }
}
$touchNorm = Get-GuardNativePath $touchText
# A literal <sep>.wt<sep> segment (the default root, as before) OR the configured slot root
# (CODAI_WT_ROOT): with a root not named ".wt" nothing matched, so neither the heartbeat nor the chat
# binding ran. For the default root both tests select exactly the same calls. The segment test accepts
# EITHER separator, because a target may legitimately be written with forward slashes on Windows too.
$wtRootN = (Get-GuardNativePath $script:WtRootG).TrimEnd($script:SepChar) + $script:SepChar
$touchesWt = (($touchNorm -match '(?i)[\\/]\.wt[\\/]') -or ($touchNorm.IndexOf($wtRootN, [StringComparison]::OrdinalIgnoreCase) -ge 0)) -and (Test-Path $script:LeaseRootG)

# ---- ADR 0020 D2: a slot's working tree, index and HEAD belong to its CURRENT lease holder -----------------
# 2026-12-24/25: sessions kept writing in slots they no longer held. WS2 ran `git reset --hard` + a commit in
# task-8 after WS9 had leased it (7 files of WS9's lost); WS5 ran a checkout in WS3's task-5; fda77477, whose
# codai/task-2 had been re-leased to WS4 (term-70088), ran `git reset --hard origin/main` there and moved WS4's
# fresh branch. agentq's own verbs refuse a non-holder since B1 (Assert-SlotWriter); a RAW git command never
# reaches agentq, so this rule refuses it here. A destructive op - reset, clean -f, checkout <anything>,
# switch, restore, stash push/pop/apply/drop/clear/branch, branch -f/-d/-D/-m/-M/-c/-C, update-ref - aimed
# at a slot agentq leases out (task-N, scratch-N, pinned) is HARD-refused unless the caller holds that slot's
# CURRENT lease, and journalled `slot-git-refused`. Option B (coordinator, 2026-12-25): the verified holder
# MAY do it in its own slot (journalled `slot-git-holder` for reset/clean); its spans are blanked out of
# $script:CmdRulesG, the text the generic $blocked rules below read. The target is `-C`/`--work-tree`/
# `--git-dir`, else a `cd`/Set-Location/Push-Location earlier in the same command, else the payload cwd.
# The caller is the payload's session_id / sessionId - this hook may run inside the resident host, so no
# process or environment can say who called. Read-only git (status, log, diff, fetch, show) is never refused.
# Out of scope (documented in ADR 0020): commit/merge/rebase/pull/cherry-pick (they refuse to overwrite
# uncommitted work and B1 covers agentq's commit), and git run from a script file the command only names.
function Get-GuardCut([string]$s, [int]$n = 300) { if (-not $s) { return '' }; $s = ($s -replace '\s+', ' ').Trim(); $s.Substring(0, [Math]::Min($n, $s.Length)) }
function Resolve-GuardDir([string]$p, [string]$base) {
  $t = "$p".Trim()
  if ($t.Length -ge 2 -and (($t[0] -eq '"' -and $t[$t.Length - 1] -eq '"') -or ($t[0] -eq [char]39 -and $t[$t.Length - 1] -eq [char]39))) { $t = $t.Substring(1, $t.Length - 2) }
  if (-not $t) { return $null }
  if ($t -eq '~' -or $t.StartsWith('~\') -or $t.StartsWith('~/')) { $t = $HOME + $t.Substring(1) }
  $t = Get-GuardNativePath $t
  try {
    if (-not [IO.Path]::IsPathRooted($t)) { if (-not $base) { return $null }; $t = [IO.Path]::Combine($base, $t) }
    $t = [IO.Path]::GetFullPath($t)
  } catch { return $null }
  $t.TrimEnd([char]'\', [char]'/')
}
$script:WtRootFullG = $null
function Get-GuardWtRootFull {
  if (-not $script:WtRootFullG) {
    $t = (Get-GuardNativePath $script:WtRootG).TrimEnd([char]'\', [char]'/')
    try { $t = [IO.Path]::GetFullPath($t).TrimEnd([char]'\', [char]'/') } catch { }
    $script:WtRootFullG = $t
  }
  $script:WtRootFullG
}
$script:PinnedG = $null
function Get-GuardPinnedSlots([string]$repo) {
  if ($null -eq $script:PinnedG) {
    $script:PinnedG = @{}
    try {
      $cfgP = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json' }
      if (Test-Path -LiteralPath $cfgP) {
        $cjP = Get-Content -LiteralPath $cfgP -Raw | ConvertFrom-Json
        if ($cjP.PSObject.Properties['pinned'] -and $cjP.pinned) { foreach ($pp in $cjP.pinned.PSObject.Properties) { $script:PinnedG[$pp.Name] = @($pp.Value | ForEach-Object { "$_" }) } }
      }
    } catch { }
  }
  if ($script:PinnedG.ContainsKey($repo)) { return @($script:PinnedG[$repo]) }
  @()
}
# <wt root>\<repo>\<slot>[\...] -> the slot, for the slots agentq LEASES OUT (task-N, scratch-N, pinned). $null
# for the shared clone, any other checkout, the root itself, and agentq's machinery slots (land, release*,
# pregate-N), which agentq's own processes write; the generic rules keep guarding those.
function Get-GuardSlotOf([string]$dir) {
  if (-not $dir) { return $null }
  $root = Get-GuardWtRootFull
  if (-not $root -or -not $dir.StartsWith($root + $script:SepChar, [StringComparison]::OrdinalIgnoreCase)) { return $null }
  $parts = @($dir.Substring($root.Length + 1).Split([char[]]@([char]'\', [char]'/'), [StringSplitOptions]::RemoveEmptyEntries))
  if ($parts.Count -lt 2) { return $null }
  $repo = $parts[0]; $slot = $parts[1]
  if ($slot -notmatch '^(task|scratch)-\d+$' -and ((Get-GuardPinnedSlots $repo) -notcontains $slot)) { return $null }
  [pscustomobject]@{ repo = $repo; slot = $slot; path = (Join-Path (Join-Path $root $repo) $slot) }
}
function Test-GuardStableId([string]$s) { "$s" -match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' }
# Who may rewrite this slot? Its lease file is the truth (<coord>\leases\<repo>\<slot>.json, written by agentq):
#   - lease.session == the caller's session id (an app/CLI session: a stable GUID);
#   - a WINDOW-keyed lease (term-<pid>, nostable-*: a VS Code window): the chat that rented it (lease.chat), or
#     - VS Code dialect only - a chat bound to THIS lease by an EARLIER call (<lease>.json.chat, same leaseId;
#     this block runs before the binding below, so a refused call never binds itself);
#   - a lease under a stable id is that conversation's alone (agentq P1): its `chat` can be a VS Code chat the
#     pre-P1 machine-wide hint adopted (live 2026-12-25: eight app leases carried chat 6230a33b), never a holder.
function Get-GuardSlotVerdict($sl, [string]$who, [bool]$vsCode) {
  $dirL = Join-Path $script:LeaseRootG $sl.repo
  $lf = Join-Path $dirL ($sl.slot + '.json')
  if (-not [IO.File]::Exists($lf)) {
    $qf = Join-Path $dirL ($sl.slot + '.quarantine')
    $q = $null
    if ([IO.File]::Exists($qf)) { try { $q = [IO.File]::ReadAllText($qf) | ConvertFrom-Json } catch { $q = [pscustomobject]@{ cause = 'an unreadable quarantine record' } } }
    return @{ holder = $false; why = $(if ($q) { 'quarantined' } else { 'unleased' }); lease = $null; quarantine = $q }
  }
  $l = $null
  try { $l = [IO.File]::ReadAllText($lf) | ConvertFrom-Json } catch { $l = $null }
  if (-not $l -or -not ($l.PSObject.Properties.Name -contains 'leaseId') -or -not "$($l.leaseId)") { return @{ holder = $false; why = 'unreadable'; lease = $null } }
  if (-not $who) { return @{ holder = $false; why = 'anonymous'; lease = $l } }
  $ls = if ($l.PSObject.Properties.Name -contains 'session') { "$($l.session)" } else { '' }
  if ($ls -and $ls -eq $who) { return @{ holder = $true; lease = $l } }
  if (Test-GuardStableId $ls) { return @{ holder = $false; why = 'foreign'; lease = $l } }
  $lc = if ($l.PSObject.Properties.Name -contains 'chat') { "$($l.chat)" } else { '' }
  if ($lc -and $lc -eq $who) { return @{ holder = $true; lease = $l } }
  if ($vsCode) {
    try {
      $cj = [IO.File]::ReadAllText("$lf.chat") | ConvertFrom-Json
      if ("$($cj.leaseId)" -eq "$($l.leaseId)" -and (@($cj.chats | ForEach-Object { "$_" }) -contains $who)) { return @{ holder = $true; lease = $l } }
    } catch { }
  }
  @{ holder = $false; why = 'window'; lease = $l }
}
# Each git invocation in the text: its global options, subcommand and arguments (up to the next command
# separator) and its character span. Approximate by design - the guard reads text, not a parse tree.
$script:GitInvReG = [regex]::new('(?i)(?<![\w.-])git(?:\.exe)?["'']?(?<g>' + $script:GitOptsG + ')\s+(?<sub>[a-z][a-z-]*)(?<args>[^;|&\r\n]*)')
# Case-SENSITIVE: `-c` is a config pair, `-C` the directory.
$script:GitOptReG = [regex]::new('(?<n>-C|--git-dir|--work-tree)(?:=|\s+)(?<v>"[^"]*"|''[^'']*''|[^\s;|&]+)')
$script:CdReG = [regex]::new('(?i)(?:^|[;&|({]\s*|\bthen\s+)(?:cd|chdir|sl|set-location|push-location|pushd)\s+(?:-(?:literal)?path\s+)?("[^"]*"|''[^'']*''|[^\s;|&)]+)')
$script:AssignReG = [regex]::new('\$(\w+)\s*=\s*("[^"]*"|''[^'']*'')')
function Get-GuardGitInvocations([string]$text) {
  $out = [System.Collections.Generic.List[object]]::new()
  foreach ($m in $script:GitInvReG.Matches($text)) { $out.Add([pscustomobject]@{ start = $m.Index; length = $m.Length; g = $m.Groups['g'].Value; sub = $m.Groups['sub'].Value.ToLowerInvariant(); args = $m.Groups['args'].Value }) }
  , $out
}
function Get-GuardSlotGitOp($inv) {
  $a = " $($inv.args) "
  if ($a -match '\s(--help|-h)\s') { return $null }
  $first = "$((("$($inv.args)").Trim() -split '\s+')[0])".Trim([char]34, [char]39, [char]41, [char]125)
  switch ($inv.sub) {
    'reset' { return 'reset' }
    'clean' { if ($a -cmatch '\s-[a-zA-Z]*f[a-zA-Z]*\s' -or $a -match '\s--force\s') { return 'clean -f' }; return $null }
    'checkout' { if ($first) { return 'checkout' }; return $null }
    'switch' { if ($first) { return 'switch' }; return $null }
    'restore' { return 'restore' }
    'stash' { if ($first -in 'list', 'show') { return $null }; if (-not $first -or $first.StartsWith('-')) { return 'stash push' }; return "stash $first" }
    'branch' { if ($a -cmatch '\s(-f|-D|-d|-M|-m|-C|-c|--force|--delete|--move|--copy)(?=[\s=])') { return 'branch' }; return $null }
    'update-ref' { return 'update-ref' }
  }
  $null
}
# A path argument, unquoted; a $name assigned a literal EARLIER in the same command is the one variable form
# resolved (`$w = 'E:\gh\.wt\x\task-2'; git -C $w ...`). Anything else keeps its `$` and stays unresolved.
function Expand-GuardArg([string]$v, [string]$text, [int]$before) {
  $t = "$v".Trim(); $q = ''
  if ($t.Length -ge 2 -and (($t[0] -eq '"' -and $t[$t.Length - 1] -eq '"') -or ($t[0] -eq [char]39 -and $t[$t.Length - 1] -eq [char]39))) { $q = "$($t[0])"; $t = $t.Substring(1, $t.Length - 2) }
  if ($q -ne "'" -and $t.Contains('$')) {
    $vars = @{}
    foreach ($a in $script:AssignReG.Matches($text)) { if ($a.Index -lt $before) { $vv = $a.Groups[2].Value; $vars[$a.Groups[1].Value.ToLowerInvariant()] = $vv.Substring(1, $vv.Length - 2) } }
    foreach ($k in @($vars.Keys | Sort-Object { $_.Length } -Descending)) {
      $t = [regex]::Replace($t, '(?i)\$\{' + [regex]::Escape($k) + '\}|\$' + [regex]::Escape($k) + '(?!\w)', $vars[$k].Replace('$', '$$'))
    }
  }
  $t
}
# Where does this invocation write? The -C chain (cumulative, relative to the previous one), --work-tree,
# --git-dir (a slot's .git file, or <clone>\.git\worktrees\<x> whose `gitdir` names the slot), else the last
# cd-like before it, else the payload cwd. `vouch`: may this target APPROVE the holder? A path written out
# (absolute, or relative to one) does; the bare cwd of a VS Code payload does not - its terminal persists, so
# an earlier `cd` may have moved it.
function Get-GuardGitTargets($inv, [string]$text, [string]$cwd, [bool]$cwdVouches) {
  $r = @{ dirs = [System.Collections.Generic.List[object]]::new(); unresolved = $false }
  $base = $cwd; $vouch = $cwdVouches
  foreach ($m in $script:CdReG.Matches($text)) {
    if ($m.Index -ge $inv.start) { break }
    $v = Expand-GuardArg $m.Groups[1].Value $text $m.Index
    if ($v -eq '-' -or $v.Contains('$') -or $v.Contains('%')) { $r.unresolved = $true; $base = $null; continue }
    $rooted = $v.StartsWith('~') -or [IO.Path]::IsPathRooted((Get-GuardNativePath $v))
    $base = Resolve-GuardDir $v $base
    if ($rooted) { $vouch = $true }
  }
  $wt = $null; $wtVouch = $false; $gd = $null
  foreach ($o in $script:GitOptReG.Matches($inv.g)) {
    $v = Expand-GuardArg $o.Groups['v'].Value $text $inv.start
    if ($v.Contains('$') -or $v.Contains('%')) { $r.unresolved = $true; continue }
    $rooted = $v.StartsWith('~') -or [IO.Path]::IsPathRooted((Get-GuardNativePath $v))
    switch -CaseSensitive ($o.Groups['n'].Value) {
      '-C' { $base = Resolve-GuardDir $v $base; if ($rooted) { $vouch = $true } }
      '--work-tree' { $wt = Resolve-GuardDir $v $base; $wtVouch = $rooted -or $vouch }
      '--git-dir' { $gd = Resolve-GuardDir $v $base }
    }
  }
  if ($gd) {
    $gs = $null
    if ($gd -match '(?i)[\\/]\.git$') { $gs = $gd.Substring(0, $gd.Length - 5) }
    elseif ($gd -match '(?i)[\\/]\.git[\\/]worktrees[\\/][^\\/]+$') { try { $gf = Join-Path $gd 'gitdir'; if ([IO.File]::Exists($gf)) { $gs = Resolve-GuardDir (Split-Path -Parent ([IO.File]::ReadAllText($gf).Trim())) '' } } catch { } }
    if ($gs) { $r.dirs.Add(@{ dir = $gs; vouch = $true }) }
  }
  if ($wt) { $r.dirs.Add(@{ dir = $wt; vouch = $wtVouch }) }
  elseif ($base) { $r.dirs.Add(@{ dir = $base; vouch = $vouch }) }
  $r
}
function Write-GuardJournal([hashtable]$e) {
  try {
    $jHomeG = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
    $e.ts = [DateTime]::UtcNow.ToString('o')
    $jlG = $e | ConvertTo-Json -Compress -Depth 4
    $jmG = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
    try { try { [void]$jmG.WaitOne(2000) } catch { }; [IO.File]::AppendAllText((Join-Path $jHomeG 'journal.jsonl'), $jlG + "`n", [Text.UTF8Encoding]::new($false)) }
    finally { try { $jmG.ReleaseMutex() } catch { }; $jmG.Dispose() }
  } catch { }
}
$script:CmdRulesG = $cmd
$d2Refuse = [System.Collections.Generic.List[object]]::new()
$d2Approved = [System.Collections.Generic.List[object]]::new()
$d2Who = ''
$d2Vs = $payload.PSObject.Properties.Name -contains 'hook_event_name'
if (-not $isEditTool -and $cmd -and $cmd -match '(?i)git' -and $cmd -match '(?i)\b(reset|clean|checkout|switch|restore|stash|branch|update-ref)\b') {
  foreach ($k in 'session_id', 'sessionId') { if (-not $d2Who -and $payload.PSObject.Properties.Name -contains $k -and $payload.$k) { $d2Who = "$($payload.$k)" } }
  $d2Cwd = ''
  if ($payload.PSObject.Properties.Name -contains 'cwd' -and $payload.cwd) { $d2Cwd = "$($payload.cwd)" }
  foreach ($container in $payload.tool_input, $payload.toolInput) {
    if (-not $d2Cwd -and $container -and $container -isnot [string] -and $container.PSObject.Properties.Name -contains 'cwd' -and $container.cwd) { $d2Cwd = "$($container.cwd)" }
  }
  $d2Cwd = Resolve-GuardDir $d2Cwd ''
  $d2Root = Get-GuardWtRootFull
  $d2NearSlot = ($touchNorm -match '(?i)[\\/]\.wt[\\/]') -or ($d2Root -and $touchNorm.IndexOf($d2Root, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
    ($d2Cwd -and $d2Root -and $d2Cwd.StartsWith($d2Root, [StringComparison]::OrdinalIgnoreCase))
  foreach ($inv in (Get-GuardGitInvocations $cmd)) {
    $op = Get-GuardSlotGitOp $inv
    if (-not $op) { continue }
    $tg = Get-GuardGitTargets $inv $cmd $d2Cwd (-not $d2Vs)
    $span = $cmd.Substring($inv.start, $inv.length)
    if ($tg.unresolved -and $d2NearSlot) { $d2Refuse.Add(@{ op = $op; why = 'unresolved'; slot = $null; lease = $null; quarantine = $null; text = $span }); continue }
    $any = $false; $mine = $true; $mineSlots = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $tg.dirs) {
      $sl = Get-GuardSlotOf $t.dir
      if (-not $sl) { continue }
      $any = $true
      $v = Get-GuardSlotVerdict $sl $d2Who $d2Vs
      if ($v.holder) {
        # Approve only a target the command spells out, in a slot that exists (a failed `cd` leaves PowerShell
        # in the previous directory and runs the git command there).
        if (-not $t.vouch -or -not [IO.Directory]::Exists($sl.path)) { $mine = $false } else { $mineSlots.Add($sl) }
        continue
      }
      $mine = $false
      $d2Refuse.Add(@{ op = $op; why = $v.why; slot = $sl; lease = $v.lease; quarantine = $v.quarantine; text = $span })
    }
    if ($any -and $mine) { $d2Approved.Add(@{ inv = $inv; op = $op; slots = $mineSlots }) }
  }
}
if ($d2Refuse.Count) {
  $d2Head = "BLOCKED by guard (HARD, ADR 0020): a slot belongs to its lease holder - only the session holding a slot's CURRENT lease may reset, clean, check out, switch, restore, stash or force-move a branch in it."
  $d2Lines = [System.Collections.Generic.List[string]]::new()
  foreach ($rf in $d2Refuse) {
    $sl = $rf.slot; $l = $rf.lease
    $where = if ($sl) { "$($sl.repo)/$($sl.slot)" } else { '' }
    $hold = if ($l) { "$($l.session)" } else { '' }
    $lid = if ($l) { "$($l.leaseId)" } else { '' }
    $purp = if ($l -and $l.PSObject.Properties.Name -contains 'purpose') { "$($l.purpose)" } else { '' }
    $line = switch ($rf.why) {
      'foreign' { "git $($rf.op) would rewrite $where, which is leased by $hold (lease $lid, '$purp') - this session ($d2Who) is not its holder." }
      'window' { "git $($rf.op) would rewrite $where, which window $hold leased for chat $(if ($l.PSObject.Properties.Name -contains 'chat' -and $l.chat) { $l.chat } else { '<none recorded>' }) (lease $lid, '$purp') - this caller ($d2Who) is not that chat. If this chat does hold it: agentq unlease -LeaseId $lid, then lease it again from this chat." }
      'anonymous' { "git $($rf.op) would rewrite $where (leased by $hold, lease $lid): this tool call carries no session id, so the guard cannot verify that you hold it." }
      'unreadable' { "git $($rf.op) would rewrite $where, whose lease record cannot be read - refused until it can be (fail closed)." }
      'unleased' { "git $($rf.op) would rewrite $where, which is not leased by anyone - the next 'agentq lease' may be handed this tree. Lease it first: agentq lease -Repo $($sl.repo) -Slot $($sl.slot) -Purpose '<why>'." }
      'quarantined' {
        $qh = if ($rf.quarantine -and $rf.quarantine.PSObject.Properties.Name -contains 'holderSession') { "$($rf.quarantine.holderSession)" } else { 'its last writer' }
        $qc = if ($rf.quarantine -and $rf.quarantine.PSObject.Properties.Name -contains 'cause') { "$($rf.quarantine.cause)" } else { '' }
        "git $($rf.op) would rewrite $where, which is QUARANTINED for $qh's uncommitted work ($qc). Its holder takes it back AS IT IS with: agentq lease -Repo $($sl.repo) -Slot $($sl.slot) -Purpose '<why>'; anyone else: agentq recover lists the backups. Nobody rewrites it unleased."
      }
      default { "git $($rf.op) targets a path the guard cannot resolve (a variable or a computed path) next to an agentq slot, so it cannot tell whose slot it rewrites. Write the slot path out: git -C <slot path> $($rf.op) ..." }
    }
    $d2Lines.Add($line)
  }
  # The owner's command-ticket is the one override of a HARD block (lazy-loaded at script scope, as below).
  if (-not $script:CtLibTried) {
    $script:CtLibTried = $true
    try { if (Test-Path -LiteralPath $ctLib) { . $ctLib; $script:CtLibLoaded = $true } } catch { }
    if (-not $script:CtLibLoaded) { . $script:CtStubs }
  }
  $d2Covered = $false
  try { $d2Covered = [bool](Test-CommandTicketCovers -Command $cmd -Reason $d2Head) } catch { $d2Covered = $false }
  if ($d2Covered) {
    try { [IO.File]::AppendAllText((Join-Path $script:CoordG 'command-ticket-uses.jsonl'), (@{ ts = (Get-Date).ToString('o'); tool = $tool; why = $d2Head; cmd = $cmd; session = $d2Who } | ConvertTo-Json -Compress) + "`n") } catch { }
    $script:RealStderr.Write("ALLOWED by owner command-ticket: $d2Head" + [Environment]::NewLine)
  } else {
    foreach ($rf in $d2Refuse) {
      Write-GuardJournal @{
        event = 'slot-git-refused'; resource = $(if ($rf.slot) { "slot:$($rf.slot.repo):$($rf.slot.slot)" } else { 'slot:unresolved' }); repo = $(if ($rf.slot) { $rf.slot.repo } else { '' })
        session = $d2Who; holderSession = $(if ($rf.lease) { "$($rf.lease.session)" } else { '' }); holderLease = $(if ($rf.lease) { "$($rf.lease.leaseId)" } else { '' })
        op = $rf.op; why = $rf.why; tool = $tool; cmd = (Get-GuardCut $rf.text 300)
      }
    }
    [Console]::Error.WriteLine($d2Head)
    foreach ($x in $d2Lines) { [Console]::Error.WriteLine("  $x") }
    [Console]::Error.WriteLine("Why: 2026-12-24/25 sessions kept writing in slots they no longer held - WS2 reset task-8 after WS9 leased it (7 files lost), WS5 checked out in WS3's task-5, fda77477 reset task-2 after it was re-leased to WS4.")
    [Console]::Error.WriteLine("If the slot was yours, your lease ended (released, reclaimed or re-leased): stop writing there. 'agentq lease -Purpose <why>' gives you a slot of your own; 'agentq recover' lists the backups of anything a reset displaced. Read-only git (status, log, diff, fetch, show) stays allowed.")
    [Console]::Error.WriteLine("Command: $cmd")
    [Console]::Error.WriteLine("OWNER-ONLY override (no agent override): & `"$(Join-Path $env:USERPROFILE '.copilot\hooks\command-ticket.ps1')`" -Issue -Hours 1 -Reason '<why>' -Match '<regex matching THIS command>'")
    Signal-Blocked 'a slot belongs to its lease holder'
    Deny-Exit -HardBlock -HardBlockNote 'a destructive git operation in an agentq slot is allowed to its current lease holder only (ADR 0020)'
  }
}
if ($d2Approved.Count) {
  $d2Chars = $script:CmdRulesG.ToCharArray()
  foreach ($ap in $d2Approved) {
    # refs/stash is shared by EVERY worktree of a repo: the stash traps below stay in force for the holder too.
    if ("$($ap.op)" -like 'stash*') { continue }
    for ($i = $ap.inv.start; $i -lt ($ap.inv.start + $ap.inv.length); $i++) { $d2Chars[$i] = ' ' }
    if ($ap.op -in 'reset', 'clean -f') {
      foreach ($s in $ap.slots) { Write-GuardJournal @{ event = 'slot-git-holder'; resource = "slot:$($s.repo):$($s.slot)"; repo = $s.repo; session = $d2Who; op = $(if ($ap.op -eq 'reset') { 'reset' } else { 'clean' }); tool = $tool; cmd = (Get-GuardCut $cmd.Substring($ap.inv.start, $ap.inv.length) 300) } }
    }
  }
  $script:CmdRulesG = -join $d2Chars
}

# The chat (not a shell) is what works in a slot. A chat that WORKS in a leased slot - an edit inside
# it, or a command that names it - is bound to that lease: <coord>/chats/<chat>.json lists the leases,
# and <lease>.json.chat lists the chats. Binding happens from any call of that chat, but the KEEP-ALIVE
# is only refreshed by a call that NAMES the slot (the binding loop in (1) adds the chat once; the loop
# in (2) is what touches the clock): agentq counts a recent touch like a live owner process
# (agentq-v2.ps1 Read-Leases), and <lease>.json.chat ages with the work clock since 2026-11-19.
# 185 lease-break + 40 lease-expire in 7 days came from leases whose owner shell had ended while the
# chat was still working elsewhere - and the older rule (EVERY call refreshed it) kept a chat that had
# moved on holding its slot for hours.
# Reads never bind (looking at another agent's slot is not working in it), nor do agentq's own
# inspection and maintenance verbs. AGENTQ_NO_CHAT_KEEPALIVE=1 turns it off.
$chatId = ''
foreach ($k in 'session_id', 'sessionId') { if (-not $chatId -and $payload.PSObject.Properties.Name -contains $k -and $payload.$k) { $chatId = "$($payload.$k)" } }
if ($chatId -and $env:AGENTQ_NO_CHAT_KEEPALIVE -ne '1') {
  try {
    $utf8G = New-Object Text.UTF8Encoding $false
    $nowG = [DateTime]::UtcNow
    # TASK 2 (agentq side): record WHICH chat this tool call belongs to, immediately before it runs. agentq
    # has no chat id on its command line, and a slot take-over has to tell a SIBLING chat of the same session
    # (a different worker, which can lose the other chat's unsaved tree) from the chat that actually held it -
    # the suppression used to key on the session, so a sibling chat re-leased a slot over another chat's
    # unsaved work with no announcement. agentq reads this one-line file (Get-CurrentChatId) and treats it as
    # fresh for `chatNowSec` seconds (default 30); without it agentq NEVER suppresses a take-over note.
    # ADR 0020 (2026-12-25): ONLY a VS Code payload writes it. The hint exists for VS Code windows (an agentq
    # call there resolves its chat from it, and the lease records that chat as its renter); an app/CLI session
    # is a stable id agentq never reads a hint for (P1). Were app payloads to write it, an app session's id
    # would become a VS Code lease's renting chat - and D2 above would then take that session for its holder.
    if ($payload.PSObject.Properties.Name -contains 'hook_event_name') { try {
      $chatDir0 = Join-Path $script:CoordG 'chats'
      [void][IO.Directory]::CreateDirectory($chatDir0)
      [IO.File]::WriteAllText((Join-Path $chatDir0 '.last.json'), (@{ chatId = $chatId; at = $nowG.ToString('o') } | ConvertTo-Json -Compress), $utf8G)
      # CHATHINTPERSESSION20261128: ALSO write a per-WINDOW hint keyed by the agent-host pid (the hook's
      # parent), so agentq can prefer the hint of ITS window over the single machine-wide .last.json that any
      # chat of any window rewrites. The parent pid is CHEAP only under PowerShell 7 ((Get-Process -Id $PID).Parent,
      # ~60 ms); under Windows PowerShell 5.1 - how VS Code spawns this hook - .Parent is null and the fallback
      # would be a CIM query at ~1557 ms on EVERY tool call (measured 2026-12-11), which is refused: no pid, the
      # extra hint is simply skipped and agentq keeps today's behaviour. Cost when it cannot resolve: a try/catch
      # around one property read. Never blocks, never fails the call.
      try {
        $hostProcG = (Get-Process -Id $PID -ErrorAction Stop).Parent
        if ($hostProcG -and $hostProcG.Id) {
          [IO.File]::WriteAllText((Join-Path $chatDir0 ('.last-' + $hostProcG.Id + '.json')), (@{ chatId = $chatId; at = $nowG.ToString('o'); hostPid = $hostProcG.Id } | ConvertTo-Json -Compress), $utf8G)
        }
      } catch { }
    } catch { } }
    $chatDir = Join-Path $script:CoordG 'chats'
    $chatFile = Join-Path $chatDir (($chatId -replace '[^A-Za-z0-9._-]', '_') + '.json')
    $bound = @{}   # lease file -> lease id
    if ([IO.File]::Exists($chatFile)) {
      try { foreach ($b in @((([IO.File]::ReadAllText($chatFile)) | ConvertFrom-Json).leases)) { if ($b -and $b.file -and $b.id) { $bound["$($b.file)"] = "$($b.id)" } } } catch { }
    }
    # Cost: Get-GuardLeases walks every lease file. It is skipped when this call names no slot AND the
    # chat is bound to none - the common case by far (the hook runs on every tool call). NEVER an early
    # exit here: the destructive-command checks below must still run (a guard that fails open is worse
    # than no guard).
    $noLeaseWork = (-not $touchesWt) -and (-not $bound.Count)
    $dirty = $false
    # (1) bind: this call works in a leased slot
    $works = $isEditTool -or ($cmd -and $cmd -notmatch '(?i)agentq(-v2)?(\.ps1)?[''"]?\s+(status|log|since|lease-check|doctor|unlease|sweep|break|metrics|slo|prune|probe)\b')
    if ($touchesWt -and $works -and -not $noLeaseWork) {
      foreach ($l in @(Get-GuardLeases)) {
        if (-not $l.id -or -not (Test-NamesDir $touchNorm $l.path)) { continue }
        if ($bound[$l.file] -ne $l.id) { $bound[$l.file] = $l.id; $dirty = $true }
        $cf = "$($l.file).chat"
        $chats = @()
        if ([IO.File]::Exists($cf)) { try { $cj = ([IO.File]::ReadAllText($cf)) | ConvertFrom-Json; if ("$($cj.leaseId)" -eq $l.id) { $chats = @($cj.chats | ForEach-Object { "$_" } | Where-Object { $_ }) } } catch { } }
        if ($chats -notcontains $chatId) {
          $chats = @(@($chats) + $chatId | Select-Object -Last 8)
          [IO.File]::WriteAllText($cf, (@{ leaseId = $l.id; chats = @($chats) } | ConvertTo-Json -Compress), $utf8G)
        }
        # WORK clock (2026-11-19): "the chat is busy" is not "someone works in this slot". <lease>.json.work
        # is touched ONLY by a call that names the slot, and agentq treats it as the primary liveness beat:
        # a lease whose slot nobody touches is reclaimed after leaseIdleMin, however busy the chat is.
        $wf = "$($l.file).work"
        if ([IO.File]::Exists($wf)) { [IO.File]::SetLastWriteTimeUtc($wf, $nowG) } else { [IO.File]::WriteAllText($wf, $chatId, $utf8G) }
      }
    }
    # (2) keep alive ONLY while the chat WORKS in the slot (ideas 1+7). The old code refreshed
    # <lease>.json.chat on EVERY tool call of a bound chat, so a chat that moved on elsewhere kept the
    # lease almost forever - it only fell to leaseMaxIdleMin (measured 2026-11-19: 17 leases, several idle
    # 5-7 h, none stale because a bound chat was fresh). <lease>.json.chat now ages like the work clock:
    # only a call that NAMES the slot refreshes it, so the grace expires once the chat stops working there -
    # which is what lets agentq (or `lease -Reclaim`) take the slot back.
    $namedFiles = @{}
    if ($touchesWt -and -not $noLeaseWork) {
      foreach ($l in @(Get-GuardLeases)) { if ($l.id -and (Test-NamesDir $touchNorm $l.path)) { $namedFiles[$l.file] = $true } }
    }
    foreach ($lf in $(if ($noLeaseWork) { @() } else { @($bound.Keys) })) {
      $same = $false
      if ([IO.File]::Exists($lf)) { try { $same = ([IO.File]::ReadAllText($lf)) -match ('"leaseId"\s*:\s*"' + [regex]::Escape($bound[$lf]) + '"') } catch { $same = $true } }
      if (-not $same) { $bound.Remove($lf); $dirty = $true; continue }
      if (-not $namedFiles[$lf]) { continue }   # an unrelated call: no keep-alive
      $cf = "$lf.chat"
      if ([IO.File]::Exists($cf)) { [IO.File]::SetLastWriteTimeUtc($cf, $nowG) }
      else { [IO.File]::WriteAllText($cf, (@{ leaseId = $bound[$lf]; chats = @($chatId) } | ConvertTo-Json -Compress), $utf8G) }
    }
    if ($dirty) {
      if ($bound.Count) {
        [void][IO.Directory]::CreateDirectory($chatDir)
        $rows = @(foreach ($lf in $bound.Keys) { @{ id = $bound[$lf]; file = $lf } })
        [IO.File]::WriteAllText($chatFile, (@{ chat = $chatId; leases = @($rows) } | ConvertTo-Json -Compress -Depth 4), $utf8G)
      } elseif ([IO.File]::Exists($chatFile)) { [IO.File]::Delete($chatFile) }
    } elseif ($bound.Count) { [IO.File]::SetLastWriteTimeUtc($chatFile, $nowG) }
    # (2b) 2026-12-20: an edit inside a slot that has NO lease - the chat's lease ended and it was never told.
    if ($isEditTool -and $touchesWt) {
      $seenNl = @{}
      foreach ($m in [regex]::Matches($touchNorm, ([regex]::Escape($wtRootN) + '([A-Za-z0-9._-]+)[\\/]([A-Za-z0-9._-]+)[\\/]'), 'IgnoreCase')) {
        $rpNl = $m.Groups[1].Value; $slNl = $m.Groups[2].Value; $keyNl = "$rpNl--$slNl"
        if ($seenNl[$keyNl]) { continue }; $seenNl[$keyNl] = $true
        if ([IO.File]::Exists((Join-Path (Join-Path $script:LeaseRootG $rpNl) "$slNl.json"))) { continue }
        if (-not [IO.File]::Exists((Join-Path (Join-Path (Join-Path $script:WtRootG $rpNl) $slNl) '.git'))) { continue }
        # additionalContext is billed on every call: say it once per chat and slot in 10 minutes
        $mkNl = Join-Path $chatDir ('.nolease-' + (("$chatId--$keyNl") -replace '[^A-Za-z0-9._-]', '_'))
        if ([IO.File]::Exists($mkNl) -and ($nowG - [IO.File]::GetLastWriteTimeUtc($mkNl)).TotalMinutes -lt 10) { continue }
        [void][IO.Directory]::CreateDirectory($chatDir)
        [IO.File]::WriteAllText($mkNl, '', $utf8G)
        if (-not $script:WarnNotes) { $script:WarnNotes = [System.Collections.Generic.List[string]]::new() }
        $script:WarnNotes.Add("agentq: NO LEASE on $rpNl/$slNl - this edit writes into a slot nobody holds (your lease ended or was broken). Any chat's next 'agentq lease' may be handed this tree and reset it. Run 'agentq lease' again before writing more, and 'agentq recover' lists the backups of what a reset displaced.")
      }
    }
    # (3) who releases: `agentq unlease -LeaseId x` typed by a chat is recorded next to the lease, so the
    # journal can tell "the worker gave its slot back from another shell" from "someone else took it".
    # A chat that holds a lease often releases it from a script file (a cleanup or handoff script), and
    # then the command text names only the script: such a release was journaled as a slot taken from a
    # live chat. For a chat bound to a lease, the small script files the command runs are read as well.
    $relText = "$cmd"
    if ($cmd -and $bound.Count -and $cmd -match '(?i)\.ps1') {
      $cwdG = ''
      foreach ($container in $payload, $payload.tool_input, $payload.toolInput) {
        if (-not $cwdG -and $container -and $container -isnot [string] -and $container.PSObject.Properties.Name -contains 'cwd' -and $container.cwd) { $cwdG = "$($container.cwd)" }
      }
      $nRead = 0
      foreach ($m in [regex]::Matches($cmd, '(?i)"([^"]+\.ps1)"|''([^'']+\.ps1)''|([^\s"''`;|&<>()]+\.ps1)')) {
        if ($nRead -ge 3) { break }
        $sp = "$($m.Groups[1].Value)$($m.Groups[2].Value)$($m.Groups[3].Value)"
        try {
          if (-not [IO.Path]::IsPathRooted($sp)) { if ($cwdG) { $sp = Join-Path $cwdG $sp } else { continue } }
          $fi = New-Object IO.FileInfo $sp
          # agentq's own scripts are far larger than this; a release script is a few lines
          if ($fi.Exists -and $fi.Length -le 65536) { $nRead++; $relText += "`n" + [IO.File]::ReadAllText($fi.FullName) }
        } catch { }
      }
    }
    if ($relText -match '(?i)\bunlease\b') {
      $rids = @([regex]::Matches($relText, '(?i)-LeaseId\s+[''"]?([0-9a-f]{6,})') | ForEach-Object { $_.Groups[1].Value })
      if ($rids.Count) { foreach ($l in @(Get-GuardLeases)) { if ($l.id -and $rids -contains $l.id) { [IO.File]::WriteAllText("$($l.file).release", $chatId, $utf8G) } } }
    }
  } catch { }
}

# ---- shared-clone predicate (mirrors agentq Assert-SharedCloneWriteAllowed, 2026-11-22) ------
# A hook cannot import agentq.ps1, so the test is written ONCE here so Rule A (a raw git commit)
# and Rule B (a plan/*.csv write) cannot drift apart. True ONLY for the repo's MAIN working tree
# (a leased slot is a LINKED worktree: git-dir != git-common-dir) that agentq-config.json marks
# sharedCloneMode=refuse (a per-repo sharedCloneModeRepos entry wins) and that HAS slots
# (<parent-of-top>\.wt\<repo> or <CODAI_WT_ROOT|E:\gh\.wt>\<repo>, per repo - see below).
# AGENTQ_SHARED_CLONE_COMMIT_OK=1 is agentq's own documented one-off
# escape and disables it. Returns @{ top = <main worktree>; repo = <name> }, or $null. Never blocks.
# All three paths come from ONE `git rev-parse`: on Windows each spawn is ~50-80 ms and Rule A/B are
# the only rules that need git, so this is the whole discovery cost of the call.
function Get-GuardSharedClone([string]$dir) {
  if (-not $dir) { return $null }
  if ($env:AGENTQ_SHARED_CLONE_COMMIT_OK -eq '1') { return $null }
  try { $lines = @(& git -C $dir rev-parse --path-format=absolute --show-toplevel --git-dir --git-common-dir 2>$null) } catch { return $null }
  if ($LASTEXITCODE -ne 0 -or $lines.Count -lt 3) { return $null }   # not a repo, or cannot prove it
  $top = "$($lines[0])".Trim(); $gd = "$($lines[1])".Trim(); $cd = "$($lines[2])".Trim()
  $norm = { param($p) ([IO.Path]::GetFullPath("$p")).TrimEnd('\', '/').ToLowerInvariant() }
  if ((& $norm $gd) -ne (& $norm $cd)) { return $null }    # a linked worktree (leased slot): fine
  $commonRoot = Split-Path $cd -Parent
  if ((& $norm $top) -ne (& $norm $commonRoot)) { return $null }
  $scRepo = Split-Path $top -Leaf
  $scMode = 'warn'
  try {
    $cfgF = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json' }
    if (Test-Path -LiteralPath $cfgF) {
      $cj = Get-Content -LiteralPath $cfgF -Raw | ConvertFrom-Json
      if ($cj.PSObject.Properties['sharedCloneMode'] -and $cj.sharedCloneMode) { $scMode = "$($cj.sharedCloneMode)" }
      $scRepos = if ($cj.PSObject.Properties['sharedCloneModeRepos']) { $cj.sharedCloneModeRepos } else { $null }
      if ($scRepos -and $scRepos.PSObject.Properties[$scRepo]) { $scMode = "$($scRepos.PSObject.Properties[$scRepo].Value)" }
    }
  } catch { return $null }
  if ($scMode -ne 'refuse') { return $null }
  # The repo must HAVE slots (ADR 0009 stage 0 / OQ-008: an unprovisioned repo keeps the advisory, so its
  # agent is never left with nowhere to work). 2026-11-25: this checked the legacy sibling only
  # (`<clone>\.wt\<repo>`), which is right only for a clone directly under the fleet root - so for every
  # NESTED clone (E:\gh\frontiers\<repo>) it read "no slots" and the deny could not fire at all, while
  # agentq's own guard refused the commit: the two halves disagreed exactly where it mattered.
  # Both roots, per repo: the managed one (CODAI_WT_ROOT, else E:\gh\.wt - the same fallback Get-WtRoot
  # uses) and the legacy sibling, so a fleet mid-migration keeps working.
  $wtRoot = if ($env:CODAI_WT_ROOT) { $env:CODAI_WT_ROOT } elseif ($IsWindows) { 'E:\gh\.wt' } else { '/work/.wt' }
  $siblingSlots = Join-Path (Split-Path $top -Parent) ('.wt' + [IO.Path]::DirectorySeparatorChar + $scRepo)
  $managedSlots = Join-Path $wtRoot $scRepo
  if (-not (Test-Path -LiteralPath $siblingSlots) -and -not (Test-Path -LiteralPath $managedSlots)) { return $null }
  return [pscustomobject]@{ top = $top; repo = $scRepo }
}
# The path-based caller (Rule B) already knows the repo root and only needs the verdict.
function Test-GuardSharedClone([string]$repoTop) {
  $sc = Get-GuardSharedClone $repoTop
  if ($sc) { return $sc.repo }
  return $null
}

# Resolve a written path to the repo that encloses it, inside the fleet root.
# 2026-11-25: this was a single regex pinned to ONE level under the root
# (`^<root>\<repo>\<rel>`), which recognised E:\gh\<repo>\... and nothing else - so every NESTED clone
# (E:\gh\frontiers\<repo>\...) was invisible to the edit rule, and the editor half of the shared-clone
# policy could not fire where the fleet actually lives. Walk UP instead: the nearest ancestor below the
# fleet root that owns a `.git` DIRECTORY is the repo, whatever its depth. `.git` being a FILE is what a
# LINKED worktree (a leased slot) looks like, so slots resolve to nothing and stay writable; the slots
# root itself (`.wt`) is refused explicitly.
function Resolve-GuardRepoPath([string]$file, [string]$root) {
    $p = Get-GuardNativePath "$file"
    $rootN = (Get-GuardNativePath "$root").TrimEnd($script:SepChar)
    if (-not $p.StartsWith($rootN + $script:SepChar, [StringComparison]::OrdinalIgnoreCase)) { return $null }
  $dir = Split-Path -Parent $p
  while ($dir -and $dir.Length -gt $rootN.Length) {
    $name = Split-Path -Leaf $dir
    if ($name -eq '.wt') { return $null }
    if (Test-Path -LiteralPath (Join-Path $dir '.git') -PathType Container) {
      return [pscustomobject]@{ dir = $dir; repo = $name; rel = $p.Substring($dir.Length).TrimStart('\') }
    }
    $parent = Split-Path -Parent $dir
    if (-not $parent -or $parent -eq $dir) { return $null }
    $dir = $parent
  }
  return $null
}

# ---- shared-clone source writes (2026-10-17) -----------------------------------------------
# Drafts edited directly in the shared clone (E:\gh\<repo>) stay behind after the same work lands
# from a worktree slot in another form; git-autosync then cannot fast-forward (codai/brivio/
# dragoscatalin/dashy/vmui were 1-26 days behind on exactly that). Non-blocking advisory, emitted
# by Flush-Stderr on the allow path. Scratch, docs/plan/markdown and non-repo paths are exempt.
# CODAI_SHARED_CLONE_WRITE_OK is a DELIBERATE ONE-OFF ($env: set for the command at hand). A value
# persisted at User/Machine scope (setx, System properties) is inherited by EVERY process, so
# honouring it turned that one-off into a machine-wide disarm of this control: on 2026-11-20
# HKCU:\Environment held '1', so for every agent the advisory never printed and the codai/brivio
# `refuse` deny - for edits AND for a shell `git commit` - could never fire again. A persisted
# value is now reported once, journaled as overrideScope='persisted-ignored', and ignored.
function Get-SharedCloneOverride {
  $scOvRaw = "$($env:CODAI_SHARED_CLONE_WRITE_OK)"
  $scOvPersisted = "$([Environment]::GetEnvironmentVariable('CODAI_SHARED_CLONE_WRITE_OK', 'User'))$([Environment]::GetEnvironmentVariable('CODAI_SHARED_CLONE_WRITE_OK', 'Machine'))"
  $allowed = [bool]$scOvRaw -and -not $scOvPersisted
  $scope = if ($scOvRaw -and $scOvPersisted) { 'persisted-ignored' } elseif ($allowed) { 'process' } else { 'none' }
  if ($scope -eq 'persisted-ignored' -and -not $script:ScOvWarned) {
    $script:ScOvWarned = $true
    [Console]::Error.WriteLine('guard: CODAI_SHARED_CLONE_WRITE_OK is set PERSISTENTLY (User/Machine scope) - that would disable the shared-clone advisory and the refuse deny for EVERY agent on this machine, so it is IGNORED. Clear it with: [Environment]::SetEnvironmentVariable("CODAI_SHARED_CLONE_WRITE_OK", $null, "User")')
  }
  @{ allowed = $allowed; scope = $scope }
}
$script:SharedWarn = $null
if ($isEditTool) {
  # EVERY path the call writes, not just the first. A multi-file patch carries one
  # `*** Update File:` / `*** Add File:` / `*** Delete File:` header per file, and reading only the
  # first one let ONE tool call write source into the READ-ONLY shared clone while its other hunks
  # were legitimate (measured 2026-11-25: hunks 1-2 in a leased slot, hunk 3 in E:\gh\codai -- the
  # guard inspected the slot, allowed the call, and the shared clone was edited by an agent that
  # believed it was writing in a slot). The verdict further down is therefore WHOLE-CALL: one refused
  # path refuses the call, because the caller asked for all of them at once.
  $wps = [System.Collections.Generic.List[string]]::new()
  foreach ($container in $payload.tool_input, $payload.toolInput) {
    if (-not $container -or $container -is [string]) { continue }
    foreach ($k in 'filePath', 'path', 'file') { if ($container.PSObject.Properties.Name -contains $k -and $container.$k) { $wps.Add("$($container.$k)") } }
    if ($container.PSObject.Properties.Name -contains 'input' -and "$($container.input)") {
      foreach ($m in [regex]::Matches("$($container.input)", '\*\*\* (?:Update|Add|Delete) File: ([^\r\n]+)')) { $wps.Add($m.Groups[1].Value.Trim()) }
    }
  }
  # $wp stays the FIRST path: Rule B below and the older single-path readers use it.
  $wp = if ($wps.Count) { "$($wps[0])" } else { $null }
  $ghRoot = if ($env:CODAI_GH_ROOT) { $env:CODAI_GH_ROOT } else { 'E:\gh' }
  $scHard = [System.Collections.Generic.List[string]]::new()
  foreach ($one in $wps) {
    $info = Resolve-GuardRepoPath $one $ghRoot
    if ($info) {
      $repoDir = $info.dir; $rel = $info.rel
      $exempt = $rel -match '(?i)^(\.copilot-tmp|\.git|plan|docs|memories)\\' -or $rel -match '(?i)\.(md|mdx|txt|csv)$'
      if (-not $exempt) {
        # ADR 0004 (W4-1): mode from agentq-config.json (sharedCloneModeRepos.<repo> wins over sharedCloneMode).
        $scRepo = Split-Path -Leaf $repoDir
        $scMode = 'warn'
        try {
          $cfgF = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json' }
          if (Test-Path -LiteralPath $cfgF) {
            # No -AsHashtable: VS Code runs this hook in Windows PowerShell 5.1, where that switch does
            # not exist, so the configured mode was silently ignored there (always 'warn').
            $cj = Get-Content -LiteralPath $cfgF -Raw | ConvertFrom-Json
            if ($cj.PSObject.Properties['sharedCloneMode'] -and $cj.sharedCloneMode) { $scMode = "$($cj.sharedCloneMode)" }
            $scRepos = if ($cj.PSObject.Properties['sharedCloneModeRepos']) { $cj.sharedCloneModeRepos } else { $null }
            if ($scRepos -and $scRepos.PSObject.Properties[$scRepo]) { $scMode = "$($scRepos.PSObject.Properties[$scRepo].Value)" }
          }
        } catch { }
        # ADR 0009 stage 0 (OQ-008): a repo marked refuse that has NO slots of its own keeps the
        # ADVISORY, so its agent is never left with nowhere to work. Same rule as Get-GuardSharedClone
        # (one predicate, so the edit rule and Rule A/B cannot disagree).
        if ($scMode -eq 'refuse' -and -not (Test-GuardSharedClone $repoDir)) { $scMode = 'warn' }
        $scOv = Get-SharedCloneOverride; $scOverride = $scOv.allowed
        if ($scMode -ne 'off') {
          try {
            $jHome = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
            $jl = @{ ts = [DateTime]::UtcNow.ToString('o'); event = 'shared-write'; repo = $scRepo; paths = @($rel.Replace('\', '/')); tool = $tool; mode = $scMode; override = $scOverride; overrideScope = $scOv.scope; session = "$($payload.session_id)" } | ConvertTo-Json -Compress
            $jm = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
            try { [void]$jm.WaitOne(2000); [IO.File]::AppendAllText((Join-Path $jHome 'journal.jsonl'), $jl + "`n", [Text.UTF8Encoding]::new($false)) } finally { try { $jm.ReleaseMutex() } catch {}; $jm.Dispose() }
          } catch { }
        }
        if ($scMode -eq 'refuse' -and -not $scOverride) {
          # Recorded, not denied here: the verdict belongs to the WHOLE call (flushed after the
          # loop), so one refused path must not end the scan before the others are classified, and
          # the message must name every path so the reader sees which hunk was the refused one.
          $scHard.Add("$rel (in $repoDir)")
          continue
        }
        if ($scMode -eq 'off' -or $scOverride) { $script:SharedWarn = $null } else {
        $script:SharedWarn = "WARNING (shared clone): editing $rel directly in the SHARED clone $repoDir. Other agents work here too, and a draft left behind after the same work lands from a worktree blocks git-autosync (2026-10-17). Do source work in a leased slot: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" lease -Purpose <why> [-Branch <topic>], commit + push from there, then unlease. A deliberate small fix committed right away via agentq commit is fine."
        [Console]::Error.WriteLine($script:SharedWarn)
        }
      }
    }
  }
  if ($scHard.Count) {
    [Console]::Error.WriteLine("BLOCKED by guard (HARD, ADR 0004, sharedCloneMode=refuse): " + ($scHard -join ' ; ') + " is SOURCE in a SHARED clone, which is read-only for agents.")
    [Console]::Error.WriteLine("This call names: " + ($wps -join ' , ') + ". A tool call is applied as ONE unit, so a single refused path refuses all of them - the other paths were NOT written either. Put every source path in your leased slot and re-issue the whole call.")
    [Console]::Error.WriteLine("Lease a slot: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" lease -Purpose <why> [-Branch <topic>], edit + commit + push there, then unlease. Docs, plans, markdown and .copilot-tmp stay writable here. A deliberate one-off: set CODAI_SHARED_CLONE_WRITE_OK=1 (journaled).")
    Deny-Exit -HardBlock -HardBlockNote 'at least one path in this call writes source in a shared clone; a call is applied as a unit, so it is refused whole - lease a slot, or set CODAI_SHARED_CLONE_WRITE_OK=1 for a journaled one-off'
  }

  # ---- Rule B: a plan/*.csv written in the shared clone (2026-11-22) -------------------------
  # Plan CSVs are DELIBERATELY exempt from the source-write rule above (they are tracker data an
  # agent edits in place), yet they are exactly what wedged codai for ~4 h: two tracked tracker
  # files (plan/dev-cloud-CANONICAL.csv|.md) left uncommitted made git-autosync refuse ("local
  # edit(s) collide with incoming and are still being edited"), and it reverts colliding drafts.
  # WARN, never deny: write the rows in your leased slot, or publish them.
  # Same class of bug as above, and the same fix: a multi-file patch can carry a plan/*.csv hunk
  # beside its source hunks, and only the first header used to be read (2026-11-25).
  foreach ($oneB in $wps) {
    $infoB = Resolve-GuardRepoPath $oneB $ghRoot
    if ($infoB) {
      $relB = $infoB.rel.Replace('\', '/')
      if ($relB -match '(?i)(^|/)plan/[^/]+\.csv$') {
        $scRepoB = Test-GuardSharedClone $infoB.dir
        if ($scRepoB) {
          $script:SharedWarn = "WARNING (shared clone): writing $relB directly in the SHARED clone of $scRepoB. Tracker CSVs left uncommitted here block git-autosync - it cannot move main while they exist, and it reverts colliding drafts (2026-11-22: plan/dev-cloud-CANONICAL.csv wedged codai for ~4 h). Write the rows in your leased slot, or publish them: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" publish -Paths $relB -Message `"docs(plan): ...`" -Purpose `"why`" [-Onto main]."
          [Console]::Error.WriteLine($script:SharedWarn)
        }
      }
    }
  }
}

# ---- Rule A: a raw commit in the shell of a shared clone (2026-11-22) ------------------------
# The block above only sees edit tools, so a `git commit` typed into a terminal walks straight past
# it - and that is the path that wedges a clone. It is a WARNING, not a denial (D-40 warn-by-default:
# the hard list stays force-push / reset --hard / clean -f / worktree remove --force). A warn
# shadowed by a deny for the same input would be dead code, and agentq itself still REFUSES
# `commit`/`land` in such a clone (Assert-SharedCloneWriteAllowed), so enforcement is not lost -
# this names the verb to use instead. 2026-11-18: 15 unpushed commits on codai's shared main left it
# 93 behind and git-autosync refusing for days; 2026-11-22 a single raw commit (5f3f1a3b) again left
# an unpushed commit that autosync refused to move past. The command text is matched, so a commit
# buried in a .ps1/.sh is not covered here (agentq's own verbs refuse that case). Fast prefilter
# first - the git-commit shape - and only then the shared-clone discovery. `git -C <path> commit`
# and `git commit` both match; `git log --grep commit` does not (the tokens before `commit` must be
# flags, optionally with their value).
if (-not $isEditTool -and $cmd -and $cmd -match '(?i)(^|[;&|]\s*)git\s+(?:-[^;&|\s]+(?:\s+[^;&|\s]+)?\s+)*commit\b') {
  $targetA = $null
  $mA = [regex]::Match($cmd, '(?i)\s-C\s+["'']?([^"''\s;|&]+)')
  if ($mA.Success) { $targetA = $mA.Groups[1].Value }
  if (-not $targetA) {
    $mA = [regex]::Match($cmd, '(?i)(?:set-location|cd)\s+["'']?([A-Za-z]:\\[^"''\s;|&]+|[^"''\s;|&]+)')
    if ($mA.Success) { $targetA = $mA.Groups[1].Value }
  }
  if (-not $targetA) {
    foreach ($container in $payload.tool_input, $payload.toolInput) {
      if (-not $targetA -and $container -and $container -isnot [string] -and $container.PSObject.Properties.Name -contains 'cwd') { $targetA = "$($container.cwd)" }
    }
  }
  if (-not $targetA -and $payload.cwd) { $targetA = "$($payload.cwd)" }
  if ($targetA) {
    $tnA = Get-GuardNativePath $targetA
    $scA = Get-GuardSharedClone $tnA
    if ($scA) {
      [Console]::Error.WriteLine("BLOCKED by guard (HARD, ADR 0004, sharedCloneMode=refuse): a raw 'git commit' run in $($scA.top) (the SHARED clone of $($scA.repo)). A raw commit here becomes an UNPUSHED commit and git-autosync cannot fast-forward the clone while one exists (2026-11-22: 5f3f1a3b did exactly this to codai). Work in a leased slot: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" lease -Purpose <why> [-Branch <topic>]; or publish the paths: agentq publish -Paths a,b -Message `"type(scope): msg`" -Purpose `"why`" [-Onto main].")
      Deny-Exit -HardBlock -HardBlockNote 'a raw git commit in a refuse shared clone; lease a slot or use agentq publish'
    }
  }
}

# ---- Rule A3: an AGENT must not use the shared-clone write escape (2026-12-15, owner) ---------
# CODAI_SHARED_CLONE_WRITE_OK / AGENTQ_SHARED_CLONE_COMMIT_OK are the OWNER's manual one-off escapes
# (the owner never runs through this guard). An agent SETTING them from a tool call is bypassing
# ADR 0004 - the exact shared-clone drift this guard stops. Deny only a WRITE form (assignment,
# setx, SetEnvironmentVariable): merely NAMING the variable - e.g. in a message that explains the
# rule - must not be blocked (a mention is not an escape).
$escapeName = '(CODAI_SHARED_CLONE_WRITE_OK|AGENTQ_SHARED_CLONE_COMMIT_OK)'
$escapeWrite = "(?i)(\`$(env:)?$escapeName\s*=|setx\s+['""]?$escapeName|SetEnvironmentVariable\(\s*['""]?$escapeName)"
if (-not $isEditTool -and $cmd -and $cmd -match $escapeWrite) {
  [Console]::Error.WriteLine("BLOCKED by guard (HARD, ADR 0004): an agent must NOT set CODAI_SHARED_CLONE_WRITE_OK / AGENTQ_SHARED_CLONE_COMMIT_OK - that is the OWNER's manual one-off escape, and using it from a tool call is the shared-clone drift this guard exists to stop. Do the work in a leased slot: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" lease -Purpose <why> [-Branch <topic>], commit + push there, then unlease.")
  Deny-Exit -HardBlock -HardBlockNote 'the shared-clone write/commit escape is owner-only; lease a slot'
}

# ---- ADR 0001: slot leases (E:\gh\.wt\<repo>\<slot>) --------------------------------------
# (1) Renew: any tool call whose command or file path touches a leased slot is activity for that
#     lease (cheap: a dir scan of ~/.codai/coord/leases + one file timestamp).
# (2) Protect: deleting / removing a leased slot (or a parent of one) is refused, whatever the tool.
# The lease plumbing ($script:WtRootG, Get-GuardLeases, $touchNorm, $touchesWt) is set up further up.
if ($touchesWt) {
  $norm = $touchNorm
  $gl = @(Get-GuardLeases)
  foreach ($l in $gl) { if (Test-NamesDir $norm $l.path) { try { [IO.File]::SetLastWriteTimeUtc("$($l.file).hb", [DateTime]::UtcNow) } catch { } } }
  if ($cmd) {
    $isDelete = $cmd -match '(?i)\b(Remove-Item|rm|rmdir|rd|del|ri|erase)\b' -or $cmd -match '(?i)\bgit\b[^;|&]*\bworktree\s+(remove|move|prune)\b' -or $cmd -match '(?i)\[IO\.Directory\]::Delete|Directory\.Delete|rmSync|rimraf'
    # The sanctioned tools check the lease themselves (and back up); everything else is refused.
    $viaTool = $cmd -match '(?i)(worktree|agentq|deploy-clean)\.ps1'
    if ($isDelete -and -not $viaTool) {
      # Judge each statement on its own: `rmdir /s X; Get-ChildItem E:\gh\.wt` must not read as
      # "recursive delete of E:\gh\.wt" (false positive hit live 2026-10-06).
      $segs = @((Get-GuardNativePath $cmd) -split '\s*(?:;|&&|\|\||\r?\n)\s*' | Where-Object { $_ -match '(?i)\b(Remove-Item|rm|rmdir|rd|del|ri|erase)\b|worktree\s+(remove|move|prune)|Directory\.Delete|rmSync|rimraf' })
      foreach ($l in $gl) {
        $lp = $l.path
        $parent = Split-Path -Parent $lp
        $hitsSlot = $false; $hitsParent = $false
        foreach ($sg in $segs) {
          # Only the slot ROOT (or a parent) - the holder must still be able to delete files inside it.
          if ($sg -match ('(?i)' + [regex]::Escape($lp) + '[\\/]?([''"\s]|$)')) { $hitsSlot = $true }
          if (($sg -match ('(?i)' + [regex]::Escape($parent) + '[\\/]?([''"\s]|$)') -or $sg -match ('(?i)' + [regex]::Escape((Get-GuardNativePath $script:WtRootG)) + '[\\/]?([''"\s]|$)')) -and $sg -match '(?i)(-Recurse|-r\b|/s\b|-rf?\b|recursive)') { $hitsParent = $true }
        }
        if ($hitsSlot -or $hitsParent) {
          [Console]::Error.WriteLine("BLOCKED by guard (ADR 0001): '$lp' is a LEASED worktree slot - held by $($l.who). Deleting it destroys another agent's live work (incident 2026-10-06: a cleanup removed a live worktree and a deploy slot mid-release).")
          [Console]::Error.WriteLine("Release your own slot:  pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" unlease -Repo `"$lp`" -LeaseId $($l.id)   (backs up, then frees)")
          [Console]::Error.WriteLine("Cleanup: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\worktree.ps1`" migrate|prune -All   (skips leased slots). Stale leases expire on their own (agentq sweep).")
          Signal-Blocked 'delete of leased slot'
          Deny-Exit
        }
      }
    }
  }
}
# Raw `git worktree remove` / `move` anywhere: only the tools may do it (they check leases + back up).
if ($cmd -match '\bgit\b[^;|&]*\bworktree\s+(remove|move)\b' -and $cmd -notmatch '(?i)(worktree|agentq|deploy-clean)\.ps1') {
  [Console]::Error.WriteLine("BLOCKED by guard (ADR 0001): raw 'git worktree remove/move' skips the lease check and the backup. Use: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\worktree.ps1`" remove -Path <dir>  (or unlease your slot).")
  Deny-Exit
}
# Stale-script trap (hit 3x, last 2026-10-05: a denied create_file of ship5.ps1 was run in the
# SAME parallel tool block, so the OLD script re-committed files under a wrong message). Every
# denied whole-file write leaves a marker; running a script with that path within 10 min is blocked.
$script:DeniedDir = Join-Path (Get-GuardTemp) 'copilot-guard-denied'
if (-not $isEditTool -and $cmd -and (Test-Path $script:DeniedDir)) {
  # .NET enumeration, not Get-ChildItem (~9 ms per call on this hot path); hidden files are skipped
  # exactly as Get-ChildItem without -Force skipped them.
  $deniedFiles = try { @([IO.DirectoryInfo]::new($script:DeniedDir).GetFiles() | Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::Hidden) }) } catch { @() }
  foreach ($m in $deniedFiles) {
    if ($m.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddMinutes(-10)) { Remove-Item $m.FullName -EA SilentlyContinue; continue }
    $denied = (Get-Content $m.FullName -Raw -EA SilentlyContinue).Trim()
    if (-not $denied) { continue }
    $leafD = Split-Path $denied -Leaf
    if ($cmd.IndexOf($denied, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or ($leafD -match '\.(ps1|mjs|js|ts|cmd|sh|py)$' -and $cmd -match "(^|[\\/\s'`"])$([regex]::Escape($leafD))(\s|'|`"|$)")) {
      [Console]::Error.WriteLine("BLOCKED by guard (stale script): the create_file of '$denied' was DENIED moments ago, so the file on disk is the OLD script, not what you just wrote. Write it under a NEW filename, check that the create succeeded, then run it. Never batch create_file with the run of that file.")
      Signal-Blocked 'stale script run'
      Deny-Exit
    }
  }
}
if (-not $cmd -and -not $isEditTool) { Flush-Stderr; exit 0 }

# ---- visible console windows: a Start-Process of a console host MUST hide its window (2026-12-16) --
# Measured A/B on this machine, run from a VS Code agent terminal (a ConPTY - what every agent uses):
#   Start-Process pwsh                       -> 1 NEW VISIBLE WindowsTerminal window
#   Start-Process pwsh -WindowStyle Hidden   -> 0
#   Start-Process pwsh -NoNewWindow          -> 0
#   Start-Process pwsh -RedirectStandardOutput ... -RedirectStandardError ...  -> STILL A WINDOW
#   Start-Process cmd /c ...                 -> A WINDOW;   & pwsh ... (direct call) -> 0
# ShellExecute from a pseudoconsole ALWAYS allocates a NEW console, and the default terminal (Windows
# Terminal) SHOWS it; the output redirects do NOT prevent it - and the redirect form is exactly what an
# agent reaches for to "run in background and capture output". Caught live 2026-12-16 15:06: a research
# chat's `pwsh -File ...\fetch2.ps1` popped a window over every application and stole focus (the owner
# reported these flashes repeatedly; the .out/.err files beside that script are the tell).
# Safe forms: -WindowStyle Hidden / -NoNewWindow on the SAME Start-Process, a direct call (& exe ...),
# or job-start.ps1 for background work (own hidden console + a log).
# Deliberate one-off visible console (rare): set CONSOLE_WINDOW_ALLOW=1 for that command.
if ($cmd -and $env:CONSOLE_WINDOW_ALLOW -ne '1') {
  # Backtick continuations and newlines are joined first: a wrapped Start-Process is still one command.
  $spText = ($cmd -replace '`\s*[\r\n]+', ' ') -replace '[\r\n]+', ' '
  # Already hidden: -WindowStyle Hidden in any quoting/separator form, -NoNewWindow, or a splat hash
  # (`@{ WindowStyle = 'Hidden' }` - the name then appears without the dash).
  $spHidden = ($spText -match "(?i)\bWindowStyle\b\s*[:=]?\s*['`"]?Hidden") -or ($spText -match '(?i)\bNoNewWindow\b')
  $spNames = @('pwsh', 'powershell', 'cmd', 'node', 'python', 'python3', 'py', 'git', 'wsl', 'bash', 'npm', 'npx', 'pnpm', 'yarn', 'gcloud', 'gsutil')
  if (-not $spHidden) {
    # `start` is Start-Process's own alias in PowerShell; `cmd /c start ...` is cmd's builtin - both
    # open a NEW WINDOW for a console program (unlike `start /b`, which is suppressed below).
    # Candidate extraction and suppression live in Test-VisibleConsoleSpawn (shared with the nested
    # round-4 rule below); the messages stay byte-identical to the measured round-1 ones.
    if (Test-VisibleConsoleSpawn $spText $spNames) {
        [Console]::Error.WriteLine('BLOCKED by guard-command hook: Start-Process launches a console program, and from an agent terminal (which owns no console) Windows gives the child a NEW VISIBLE console window that pops over every application and steals focus.')
        [Console]::Error.WriteLine('Hide it:  Start-Process <exe> -WindowStyle Hidden ...   (or -NoNewWindow, or call it directly: & <exe> ...)')
        [Console]::Error.WriteLine('-RedirectStandardOutput/-Error does NOT hide the window (measured 2026-12-16). For background work use job-start.ps1 (own hidden console + a log):')
        [Console]::Error.WriteLine("  pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\job-start.ps1`" -Label <x> -File <script.ps1>")
        [Console]::Error.WriteLine('A deliberate visible console (rare): prefix the command with CONSOLE_WINDOW_ALLOW=1 - only when the user asked for it.')
        Signal-Blocked 'visible console spawn'
        Deny-Exit -HardBlock -HardBlockNote 'a console window flashing over every app - add -WindowStyle Hidden/-NoNewWindow or use job-start.ps1'
    }
    # cmd's builtin `start`: `cmd /c start pwsh ...` opens a new window unless `start /b` is used.
    $csM = [regex]::Match($spText, '(?i)(^|[;&|({]\s*)cmd(\.exe)?\b[^\r\n;|&]{0,80}?\s/c\s+([^;|&]{1,300})')
    if ($csM.Success) {
      $csT = [regex]::Match($csM.Groups[3].Value, '(?i)\bstart\b\s+([^\r\n;|&]{1,200})')
      if ($csT.Success -and ($csT.Groups[1].Value -notmatch '^\s*/b\b')) {
        $csToks = @($csT.Groups[1].Value.Trim() -split '\s+' | Where-Object { $_ } | Select-Object -First 2)
        foreach ($ct in $csToks) {
          $cl = $ct.Trim([char]39, [char]34)
          if (-not $cl -or $cl[0] -eq '$' -or $cl[0] -eq '%') { continue }
          $cl = ($cl -replace '[\\/]+$', '')
          $cseg = @($cl -split '[\\/]')
          $cl = $cseg[$cseg.Count - 1] -replace '(?i)\.(exe|cmd)$', ''
          if ($spNames -contains $cl.ToLowerInvariant()) {
            [Console]::Error.WriteLine('BLOCKED by guard-command hook: `cmd /c start <console program>` opens a NEW VISIBLE console window (cmd start''s default for console apps) - the same flash class as a bare Start-Process.')
            [Console]::Error.WriteLine('Use `start /b ...` for a windowless background start, call the program directly, or use job-start.ps1 for background work with a log.')
            Signal-Blocked 'visible console spawn (cmd start)'
            Deny-Exit -HardBlock -HardBlockNote 'a console window flashing over every app - use start /b, a direct call, or job-start.ps1'
          }
        }
      }
    }
  }
  # ---- python: pythonw has no console, so its children each get a NEW VISIBLE one; an inline python
  # that spawns a console program is at least a candidate for the same class (it flashes from any
  # no-console parent), so it warns with the one flag that fixes it. Measured 2026-12-16: the original
  # incident of this class was a pythonw poller whose subprocess.run had no creationflags.
  $pyPos = [regex]::Match($spText, '(?i)(^|[;&|({]\s*)(pythonw(\.exe)?|python3?(\.exe)?|py(\.exe)?)\s')
  if ($pyPos.Success) {
    $pyProg = $pyPos.Groups[2].Value.ToLowerInvariant()
    if ($pyProg -like 'pythonw*') {
      [Console]::Error.WriteLine('BLOCKED by guard-command hook: pythonw.exe has NO console, so every console program it spawns gets a NEW VISIBLE window (the original incident of this class).')
      [Console]::Error.WriteLine('Run it as `python ...` (inherits this terminal), or keep pythonw but give every subprocess creationflags=0x08000000 (CREATE_NO_WINDOW).')
      Signal-Blocked 'pythonw spawn'
      Deny-Exit -HardBlock -HardBlockNote 'pythonw has no console - its children flash; use python or CREATE_NO_WINDOW'
    }
    $pySpawn = $spText -match '(?i)subprocess\.(run|Popen|call|check_output|check_call)\s*\(|os\.(system|popen)\s*\('
    $pyConsole = $spText -match '(?i)(^|[\s''"\[({,=])("?[^"''\s]*[\\/])?(pwsh|powershell|cmd|node|python3?|git|wsl|bash|npm|npx|pnpm|yarn|gcloud|gsutil)(\.exe|\.cmd)?(''|"|[\s\]),}]|$)'
    $pySafe = $spText -match '(?i)creationflags|CREATE_NO_WINDOW|DETACHED_PROCESS|startupinfo|STARTF_'
    if ($pySpawn -and $pyConsole -and -not $pySafe) {
      # Soft (a WARNING): from THIS terminal the child would inherit the console, so this is a
      # heuristic, not a measured window - the hard form is pythonw and explicit detach flags above.
      # Collected, not Deny-Exit'ed: a warning must never skip the HARD rules that follow (a command
      # can both spawn python and contain a destructive pattern).
      if (-not $script:WarnNotes) { $script:WarnNotes = [System.Collections.Generic.List[string]]::new() }
      $pyWarn = 'WARNING (allowed) - flagged by guard-command hook: inline python spawns a console program with no creationflags=0x08000000 (CREATE_NO_WINDOW). From a no-console parent (task, GUI app, pythonw) that is a visible window; from this terminal it is not. Add creationflags=0x08000000, or run the program directly.'
      $script:WarnNotes.Add($pyWarn)
      [Console]::Error.WriteLine($pyWarn)
    }
  }
  # ---- scheduled tasks that run a console host DIRECTLY (2026-12-16, caught live) ------------------
  # The flash the owner kept seeing at 20:13 was a SIBLING chat's one-shot retry task: `svchost` (the
  # Task Scheduler) created `pwsh -File ...rs-land4-....ps1` with no console, so Windows gave it a NEW
  # VISIBLE WindowsTerminal window in the FOREGROUND - and the task deleted itself after firing, which
  # is why a task inventory shows nothing. The machine convention that never flashes is
  # `wscript.exe <hidden-run.vbs> [--wait] <pwsh|powershell|cmd|node|...> ...`; S4U logon also works.
  # This rule judges the TEXT of the registration command, so it fires before the task exists.
  $schPos = [regex]::Match($spText, '(?i)(^|[;&|({]\s*)schtasks(\.exe)?\b[^;|&]{0,400}?(/create|/change)\b[^;|&]{0,600}')
  if ($schPos.Success) {
    $trM = [regex]::Match($schPos.Value, "(?i)/tr\s+(""([^""]{1,400})""|'([^']{1,400})'|(\S{1,400}))")
    if ($trM.Success) {
      $trVal = "$($trM.Groups[2].Value)$($trM.Groups[3].Value)$($trM.Groups[4].Value)"
      $trHidden = $trVal -match '(?i)hidden-run|wscript'
      $trConsole = $trVal -match '(?i)(^|[\s''"])("?[^"''\s]*[\\/])?(pwsh|powershell|cmd|node|python|git|wsl|bash|npm|npx|pnpm|yarn|gcloud|gsutil)(\.exe|\.cmd)?(''|"|\s|$)'
      if ($trConsole -and -not $trHidden -and $trVal -notmatch '^\s*\$') {
        [Console]::Error.WriteLine('BLOCKED by guard-command hook: this registers a scheduled task that runs a console program DIRECTLY. The Task Scheduler owns no console, so every fire creates a NEW VISIBLE console window in the foreground (a sibling chat''s one-shot retry task flashed exactly this way at 20:13 today, then deleted itself).')
        [Console]::Error.WriteLine('Register the task through the hidden runner instead:')
        [Console]::Error.WriteLine('  /TR "wscript.exe C:\Users\vladu\.copilot\bin\hidden-run.vbs --wait \"<pwsh.exe>\" -NoProfile -File \"<script.ps1>\""')
        [Console]::Error.WriteLine('(S4U logon is the other flash-free variant.) If the visible console is intended, the owner must ask for it.')
        Signal-Blocked 'visible console via scheduled task'
        Deny-Exit -HardBlock -HardBlockNote 'a scheduled task without the hidden runner flashes a console window on EVERY fire'
      }
    }
  }
  $regPos = [regex]::Match($spText, '(?i)New-ScheduledTaskAction\b[^;|&]{0,300}')
  if ($regPos.Success) {
    $exM = [regex]::Match($regPos.Value, "(?i)-Execute\s+(""([^""]{1,200})""|'([^']{1,200})'|(\S{1,200}))")
    if ($exM.Success) {
      $exVal = "$($exM.Groups[2].Value)$($exM.Groups[3].Value)$($exM.Groups[4].Value)"
      if ($exVal -and $exVal[0] -ne '$' -and $exVal -notmatch '(?i)wscript|hidden-run' -and $exVal -match '(?i)(pwsh|powershell|cmd|node|python|git|wsl|bash)(\.exe|\.cmd)?$') {
        [Console]::Error.WriteLine('BLOCKED by guard-command hook: New-ScheduledTaskAction -Execute names a console host directly; the task will flash a visible console window on every fire (see the machine convention in scripts/ops/lib/hidden-task.ps1 with hidden-run.vbs).')
        [Console]::Error.WriteLine('Use:  New-ScheduledTaskAction -Execute "wscript.exe" -Argument "<hidden-run.vbs> --wait \"<pwsh.exe>\" -NoProfile -File \"<script>\""')
        Signal-Blocked 'visible console via task action'
        Deny-Exit -HardBlock -HardBlockNote 'register through hidden-run.vbs (or S4U) so every fire stays windowless'
      }
    }
  }

  # ---- round 4 (2026-12-16): the remaining side doors to the same measured flash -------------------
  # A/B. CIM and WMI process creation (`Invoke-CimMethod ... Win32_Process ... Create`, `wmic process
  # call create`): like the Task Scheduler, these APIs own no console, so a console program started
  # this way gets a NEW VISIBLE window. Judge the FIRST executable token of the CommandLine (a console
  # name later in the line is an ARGUMENT - e.g. hidden-run.vbs is passed a pwsh path); fall back to
  # "any console name in the window" only when no CommandLine parses, exempting wscript/hidden-run.
  $cimM = [regex]::Match($spText, '(?i)(^|[;&|({]\s*)(invoke-cimmethod|icim|invoke-wmimethod|iwmi)\b[^;|&]{0,300}?\bwin32_process\b[^;|&]{0,300}?\bcreate\b[^;|&]{0,500}')
  if ($cimM.Success) {
    $cimCl = [regex]::Match($cimM.Value, "(?i)commandline\s*[=:]\s*(['""]([^'""]{1,600})['""]|(\S{1,600}))")
    $cimBad = $false
    if ($cimCl.Success) {
      $cimVal = "$($cimCl.Groups[2].Value)$($cimCl.Groups[3].Value)"
      $cimTok = ($cimVal.Trim() -split '\s+' | Where-Object { $_ } | Select-Object -First 1)
      if ($cimTok) {
        $cimLeaf = $cimTok.Trim([char]39, [char]34)
        if ($cimLeaf -and $cimLeaf[0] -ne '$' -and $cimLeaf[0] -ne '%') {
          $cimLeaf = ($cimLeaf -replace '[\\/]+$', '')
          $cseg = @($cimLeaf -split '[\\/]')
          $cimLeaf = $cseg[$cseg.Count - 1] -replace '(?i)\.(exe|cmd)$', ''
          if ($spNames -contains $cimLeaf.ToLowerInvariant()) { $cimBad = $true }
        }
      }
    } elseif ($cimM.Value -notmatch '(?i)wscript|hidden-run' -and $cimM.Value -match '(?i)(^|[\s''"\[({,=;|&])("?[^"''\s]*[\\/])?(pwsh|powershell|cmd|node|python3?|py|git|wsl|bash|npm|npx|pnpm|yarn|gcloud|gsutil)(\.exe|\.cmd)?(''|"|[\s\]),};|&]|$)') {
      $cimBad = $true
    }
    if ($cimBad) {
      [Console]::Error.WriteLine('BLOCKED by guard-command hook: CIM/WMI process creation starts a program with NO console of its own, so a console executable gets a NEW VISIBLE window (the same class as the scheduled-task flash).')
      [Console]::Error.WriteLine('Start it through the hidden runner (wscript + hidden-run.vbs) or call the program directly instead.')
      Signal-Blocked 'visible console via CIM/WMI create'
      Deny-Exit -HardBlock -HardBlockNote 'WMI/CIM create of a console program flashes a new console window - use the hidden runner'
    }
  }
  $wmicM = [regex]::Match($spText, '(?i)(^|[;&|({]\s*)wmic(\.exe)?\b[^;|&]{0,200}?\bprocess\b[^;|&]{0,200}?\bcall\s+create\b[^;|&]{0,500}')
  if ($wmicM.Success) {
    $wmicArg = [regex]::Match($wmicM.Value, "(?i)call\s+create\s+(['""]([^'""]{1,600})['""]|(\S{1,600}))")
    $wmicBad = $false
    if ($wmicArg.Success) {
      $wVal = "$($wmicArg.Groups[2].Value)$($wmicArg.Groups[3].Value)"
      $wTok = ($wVal.Trim() -split '\s+' | Where-Object { $_ } | Select-Object -First 1)
      if ($wTok) {
        $wLeaf = $wTok.Trim([char]39, [char]34)
        if ($wLeaf -and $wLeaf[0] -ne '$' -and $wLeaf[0] -ne '%') {
          $wLeaf = ($wLeaf -replace '[\\/]+$', '')
          $wseg = @($wLeaf -split '[\\/]')
          $wLeaf = $wseg[$wseg.Count - 1] -replace '(?i)\.(exe|cmd)$', ''
          if ($spNames -contains $wLeaf.ToLowerInvariant()) { $wmicBad = $true }
        }
      }
    } elseif ($wmicM.Value -notmatch '(?i)wscript|hidden-run' -and $wmicM.Value -match '(?i)(^|[\s''"\[({,=;|&])("?[^"''\s]*[\\/])?(pwsh|powershell|cmd|node|python3?|py|git|wsl|bash|npm|npx|pnpm|yarn|gcloud|gsutil)(\.exe|\.cmd)?(''|"|[\s\]),};|&]|$)') {
      $wmicBad = $true
    }
    if ($wmicBad) {
      [Console]::Error.WriteLine('BLOCKED by guard-command hook: `wmic process call create` starts a program with NO console of its own - a console executable gets a NEW VISIBLE window.')
      [Console]::Error.WriteLine('Use the hidden runner (wscript + hidden-run.vbs) or a direct call instead.')
      Signal-Blocked 'visible console via wmic create'
      Deny-Exit -HardBlock -HardBlockNote 'wmic process call create of a console program flashes a new console window'
    }
  }
  # C/D. A Start-Process hidden INSIDE another shell's -Command argument (measured gap: rule 1 anchors
  # on a statement start, so quoted inner text slipped through) and its -EncodedCommand twin. The
  # inner text is judged by the SAME helper, so -WindowStyle Hidden inside the inner string counts as
  # suppressed. An -EncodedCommand that does not decode is left alone (never guessed).
  $ncM = [regex]::Match($spText, "(?i)(^|[;&|({]\s*)(""?[^""\s]*[\\/])?(pwsh|powershell)(\.exe)?\b[^;|&]{0,200}?-(c|command|e|encodedcommand)\s+((\""([^\""]{1,1200})\"")|('([^']{1,1200})')|(\S{1,1200}))")
  if ($ncM.Success) {
    $ncFlag = $ncM.Groups[5].Value.ToLowerInvariant()
    $ncArg = "$($ncM.Groups[8].Value)$($ncM.Groups[10].Value)$($ncM.Groups[11].Value)"
    $ncInner = $ncArg
    if ($ncFlag -in 'e', 'encodedcommand') {
      $ncInner = ''
      try { $ncInner = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($ncArg.Trim())) } catch { $ncInner = '' }
    }
    if ($ncInner -and (Test-VisibleConsoleSpawn $ncInner $spNames)) {
      [Console]::Error.WriteLine('BLOCKED by guard-command hook: the -Command argument of this shell invocation contains a Start-Process of a console program with no -WindowStyle Hidden/-NoNewWindow. Hiding the OUTER shell does not hide the INNER one - the inner process opens its own new console window.')
      [Console]::Error.WriteLine('Add -WindowStyle Hidden (or -NoNewWindow) to the inner Start-Process, or call the program directly inside the -Command string.')
      Signal-Blocked 'visible console spawn (nested -Command)'
      Deny-Exit -HardBlock -HardBlockNote 'an inner Start-Process inside -Command flashes its own console window - hide it inside the string'
    }
  }
}

# pattern -> why it is blocked. Every git rule starts with $script:GitPreG (ADR 0020 D1: git's global options).
$blocked = [ordered]@{
  # Shared clone: sweeps other agents' uncommitted work into your commit.
  ($script:GitPreG + 'add\s+(-A|--all|\.)(\s|$)')   = "git add -A/. in a shared clone stages other agents' work. Stage explicit paths."
  # -am / -a / --all: combined short flags must match too.
  ($script:GitPreG + 'commit\s+(-[a-z]*a[a-z]*|--all)(\s|$)') = 'git commit -a/-am stages every tracked change, including other agents''. Stage explicit paths instead.'
  # Irreversible history / working-tree destruction.
  # --force-with-lease is safer than --force but still rewrites remote history,
  # and it appears AFTER the refspec, so the old pattern missed it entirely.
  ($script:GitPreG + 'push\s+.*(--force-with-lease|--force|-f)(\s|=|$)') = 'Force-push rewrites remote history, --force-with-lease included. Ask the user first.'
  # ADR 0020 option B: in an agentq slot the D2 block above decides instead - its current lease holder may
  # (its spans are blanked out of $script:CmdRulesG), everyone else is refused there.
  ($script:GitPreG + 'reset\s+--hard')              = 'git reset --hard destroys uncommitted work, including other agents''. Ask first. In YOUR OWN leased slot name it: git -C <slot path> reset --hard <ref> (ADR 0020: a slot''s current lease holder may).'
  ($script:GitPreG + 'clean\s+-[a-z]*f')            = 'git clean -f deletes untracked files irreversibly. Ask first. In YOUR OWN leased slot name it: git -C <slot path> clean -f... (ADR 0020).'
  # Every form of "throw away working-tree changes". In a shared clone the
  # discarded work is usually another agent's and is NOT recoverable: it was
  # never committed, and if it was never staged there is no dangling blob.
  # Destructive forms only: "checkout -- <path>", "checkout ." and
  # "checkout <ref> -- <path>". Branch work (-b/-B/--help/--track) is fine.
  ($script:GitPreG + 'checkout\s+(?!-b\b|-B\b|--help|--track|--orphan)(--\s+\S|\.(\s|$)|\S+\s+--\s+\S)') = 'git checkout -- <path> discards uncommitted changes permanently, and in a shared clone they are probably another agent''s. Use `git stash push -- <path>` if you must set changes aside, or fix forward. To switch branch, ask the user.'
  ($script:GitPreG + 'restore\b')                   = 'git restore discards uncommitted changes permanently. In a shared clone that work is probably another agent''s. Fix forward instead.'
  # Stash traps (hit twice, 2026-09-20 and 2026-09-21): flags after `--` are pathspecs, so
  # `stash push -- <path> -m msg` stashes NOTHING and the following `stash pop` applies the
  # FOREIGN stash@{0} into the shared tree (UU conflicts + staged files).
  # `git -C <dir> stash …` is how the incident command was actually written (the shared prefix takes it).
  # refs/stash is shared by every worktree of a repo, so these stay in force inside a slot too.
  ($script:GitPreG + 'stash\s+push\b.*\s--\s.*\s-(m|q|u|a|k|p)\b') = 'git stash push: flags after `--` are treated as PATHS, nothing is stashed. Put -m/-u/... BEFORE the `--`.'
  ($script:GitPreG + 'stash\s+(pop|apply|drop)(\s|$)(?!\s*[''"]?stash@\{)') = 'Bare `git stash pop/apply/drop` acts on stash@{0}, which in a shared clone is usually ANOTHER agent''s stash. Name the entry explicitly (stash@{N}) after `git stash list`.'
  # Destructive SQL.
  # Postgres accepts `TRUNCATE orders;` without TABLE, so TRUNCATE alone counts.
  # (?-i): SQL keywords in capitals only, so `rg -n truncate src` or prose does not trip it.
  '(?-i)\b(DROP\s+(TABLE|DATABASE|SCHEMA|VIEW)\b|TRUNCATE(\s+TABLE)?\s+[\w."]+(\s*,\s*[\w."]+)*\s*(;|$|\bCASCADE\b|\bRESTART\b))' = 'Destructive SQL. Ask the user before dropping or truncating.'
  'DELETE\s+FROM\s+\w+\s*(;|$)'       = 'DELETE with no WHERE clause. Ask the user first.'
  # Object storage: no undo once a bucket object is gone (security rule: irreversible actions).
  '\b(gsutil(\s+-\S+)*\s+(rm|rb)|gcloud\s+storage\s+(rm|buckets\s+delete))\b' = 'Object storage delete. Bucket objects have no undo. Ask the user first.'
  # Filesystem.
  'rm\s+-[a-z]*rf?\s+[/~]\s*$'        = 'Recursive delete of a root or home path.'
  'Remove-Item.*-Recurse.*-Force.*(C:\\|/)\s*$' = 'Recursive force delete at a drive root.'
  # Deleting a live codai1 SERVING node removes capacity the controller may NOT be able to replace:
  # measured 2026-12-07, a4 (a4-highgpu-8g) was stockout in EVERY flex zone, and a deliberately deleted
  # serving PD prefill was NOT recreated for over an hour (pd_repair_skipped reason=zone-cooldown plus
  # pd_stockout_backoff), so the pool lost a whole prefill/decode pair. The controller deletes ORPHAN
  # or DEAD nodes ITSELF via the compute REST API - never through this CLI - so the only agent reason
  # to run this is a deliberate recycle, which the owner authorises with a command-ticket.
  # The exclusion keeps the guard honest about what it protects: a `--filter` or `bulk` delete is
  # always refused, and so is any command naming a PRODUCTION node, but a throwaway probe/bake
  # instance (measured 2026-12-07: `codai1-stock-probe-<hex>`, `codai1-bake-*`) must stay
  # deletable - otherwise the stock probe that proves a zone has capacity is itself blocked, and
  # the guard blocks the very measurement it depends on.
  '\bgcloud\s+compute\s+instances\s+delete\b[^\r\n]*(--filter|\bbulk\b|codai1-(?!(stock-?probe|bake|sandbox|test|selftest|probe)\b))' = 'Deleting a live codai1 production GPU node removes serving capacity and may not be replaceable during a stockout. Recycle the ORPHAN, never a serving node. Owner command-ticket required.'
}

foreach ($pat in $blocked.Keys) {
  if ($script:CmdRulesG -match $pat) {
    $msg = $blocked[$pat]
    $isHard = ("BLOCKED by guard-command hook: $msg") -match $script:HardBlockPat
    # Owner command-ticket: the ONE sanctioned override, and only for a HARD rule (a soft rule is
    # already allowed). A valid, unexpired ticket whose -Match regex matches this exact command lets
    # it through and journals the use; absent/expired/non-matching leaves the hard block in place.
    if ($isHard) {
      if (-not $script:CtLibTried) {
        $script:CtLibTried = $true
        try { if (Test-Path -LiteralPath $ctLib) { . $ctLib; $script:CtLibLoaded = $true } } catch { }
        if (-not $script:CtLibLoaded) { . $script:CtStubs }
      }
      $covered = $false
      try { $covered = [bool](Test-CommandTicketCovers -Command $cmd -Reason $msg) } catch { $covered = $false }
      if ($covered) {
        try {
          $jt = Join-Path $script:CoordG 'command-ticket-uses.jsonl'
          [IO.File]::AppendAllText($jt, (@{ ts = (Get-Date).ToString('o'); tool = $tool; why = $msg; cmd = $cmd; session = "$($payload.session_id)" } | ConvertTo-Json -Compress) + "`n")
        } catch { }
        $script:RealStderr.Write("ALLOWED by owner command-ticket: $msg" + [Environment]::NewLine)
        continue
      }
    }
    [Console]::Error.WriteLine("BLOCKED by guard-command hook: $msg")
    [Console]::Error.WriteLine("Command: $cmd")
    if ($isHard) {
      # Owner-only: echo the exact command AND how the owner authorises it, so the block is
      # actionable instead of a dead end. The ticket is the only override; there is no agent one.
      $ct = Join-Path $env:USERPROFILE '.copilot\hooks\command-ticket.ps1'
      [Console]::Error.WriteLine('OWNER-ONLY (no agent override; the owner authorises it, then the agent may run it):')
      [Console]::Error.WriteLine("  & `"$ct`" -Issue -Hours 1 -Reason '<why>' -Match '<regex matching THIS command>'")
      [Console]::Error.WriteLine("  then run:  $cmd")
    }
    Signal-Blocked $msg
    Deny-Exit
  }
}

# Commits (policy 2026-09-27, agentq). A `git commit` WITHOUT a pathspec commits
# EVERYTHING staged, including other agents' files (7cc672f7 swallowed 43 foreign files;
# 44 more swept on 2026-09-26). Commits go through `agentq commit -Paths ...` (pathspec +
# repo commit queue + trailers + push-retry) or at least `git commit ... -- <paths>`.
# agentq itself runs git from inside its own script, which this hook never sees.
$aqPath = Join-Path $env:USERPROFILE '.copilot\bin\agentq.ps1'
if ($cmd -match ('(^|[;&|({]\s*|\bthen\s+)git(\.exe)?' + $script:GitOptsG + '\s+commit\b') -and $cmd -notmatch 'agentq\.ps1' -and
    $cmd -notmatch '\bcommit\b[^;|&]*\s--\s+\S' -and $cmd -notmatch '\bcommit\b[^;|&]*--(amend|allow-empty)\b' -and
    $cmd -notmatch '\bcommit-tree\b') {
  [Console]::Error.WriteLine("BLOCKED by guard-command hook: 'git commit' without a pathspec commits EVERYTHING staged, including other agents' files (incidents 7cc672f7, 2026-09-26).")
  [Console]::Error.WriteLine("Use:  pwsh -NoProfile -File `"$aqPath`" commit -Purpose '<why>' -Message '<type(scope): msg>' -Paths a.ts,b.ts")
  [Console]::Error.WriteLine("      (queues on commit:<repo>, commits ONLY those paths, adds Agent-Session/Agent-Purpose trailers, pushes with fetch+merge retry; -NoPush to skip the push)")
  [Console]::Error.WriteLine("Or at minimum:  git commit -m '<msg>' -- <path> <path>")
  Signal-Blocked 'git commit without pathspec'
  Deny-Exit
}

# Frozen / blocked resources (agentq mark). Refuse the matching command class so an
# incident freeze is not bypassed by a direct command. Marks live in ~/.codai/coord/marks.
$markDir = if ($env:AGENTQ_HOME) { Join-Path $env:AGENTQ_HOME 'marks' } else { Join-Path $env:USERPROFILE '.codai\coord\marks' }
if ((Test-Path $markDir) -and $cmd -notmatch 'agentq\.ps1') {
  # F3 (2026-11-23): classify the command BEFORE reading the marks and before the `git rev-parse`.
  # Which repo the cwd is in is a property of the directory, not of the command, and it is only needed
  # to match a mark to a class - so when no class matches, neither the dir scan nor the git spawn
  # (~50-80 ms on Windows) can change the outcome and both are pure overhead on every terminal call
  # while any freeze mark exists. Empty class list -> no mark can match -> nothing to read.
  $classes = @()
  if ($cmd -match '\b(pnpm|npm|yarn|turbo|next|tsc|cargo|gradlew?)\b.*\b(build|typecheck|test)\b|run-build\.ps1') { $classes += 'build' }
  if ($cmd -match '(^|[;&|({]\s*)git(\.exe)?\b[^;|&]*\s(commit|push)\b') { $classes += 'commit' }
  if ($cmd -match '\b(pnpm|npm|yarn)\s+(install|i|ci|add|remove)\b') { $classes += 'install' }
  if ($cmd -match 'deploy-clean\.ps1|deploy-[a-z0-9-]+\.(ps1|mjs)|scripts[\\/]deploy\.mjs|\bgcloud\s+(run|builds)\b|\bvercel\b|\bterraform\s+apply\b|\bdocker\s+(build|push)\b') { $classes += 'deploy' }
  $marks = @()
  if ($classes.Count) { $marks = @(Get-ChildItem $markDir -Filter '*.json' -File -EA SilentlyContinue | ForEach-Object { try { Get-Content $_.FullName -Raw | ConvertFrom-Json } catch { $null } } | Where-Object { $_ }) }
  if ($marks) {
    $repoName = $null
    try {
      $cd = git rev-parse --path-format=absolute --git-common-dir 2>$null
      if ($LASTEXITCODE -eq 0 -and $cd) { $repoName = (Split-Path -Leaf (Split-Path -Parent (Get-GuardNativePath "$cd"))).ToLowerInvariant() }
    } catch { }
    foreach ($m in $marks) {
      $r = "$($m.resource)"
      $kind = ($r -split ':')[0]
      $mRepo = if (($r -split ':').Count -ge 2) { ($r -split ':')[1] } else { $null }
      $repoOk = (-not $mRepo) -or ($mRepo -eq 'machine') -or ($repoName -and $mRepo -eq $repoName)
      if ($repoOk -and $classes -contains $kind) {
        # deploy:<repo>:<target> only blocks commands that name that target (or no target known).
        if ($kind -eq 'deploy' -and ($r -split ':').Count -ge 3) {
          $tgt = ($r -split ':')[2]
          if ($tgt -ne 'any' -and $cmd -notmatch [regex]::Escape($tgt)) { continue }
        }
        [Console]::Error.WriteLine("BLOCKED by guard-command hook: $r is $("$($m.state)".ToUpper()) since $($m.at) by $($m.session): $($m.reason)")
        [Console]::Error.WriteLine("Do not bypass a freeze. Check: pwsh -NoProfile -File `"$aqPath`" status -All")
        [Console]::Error.WriteLine("Clear it only if the reason no longer holds: pwsh -NoProfile -File `"$aqPath`" mark -Resource $r -State clear -Reason '<why safe>'")
        Signal-Blocked "$r $($m.state)"
        Deny-Exit
      }
    }
  }
}

# Playwright runs in the cloud (brivio ADR-0214, user 2026-09-28: "sa nu mai ruleze deloc pe
# masina asta"). Refuses a command that STARTS `playwright test` at a command position (start of
# line / after ; & | ( { / after cd x;), not one that merely mentions it inside a string - the
# first version blocked a .Replace() whose literal contained the text. list/show-report/install
# pass. PW_ALLOW_LOCAL=1 is the deliberate one-off escape. The config refuses too
# (apps/web/playwright.config.ts); this catches it before a dev server spins up.
$pwPos = '(^|[;&|({]\s*|\r?\n\s*)'
$pwEnv = '(\$env:[A-Z_]+\s*=\s*\S+\s*;\s*|[A-Z_]+=\S+\s+)*'
if ($cmd -notmatch 'PW_ALLOW_LOCAL\s*=\s*1' -and (
    $cmd -match ($pwPos + $pwEnv + '(npx\s+|pnpm\s+(--filter\s+\S+\s+|-F\s+\S+\s+)?exec\s+|pnpm\s+dlx\s+)?playwright(\.cmd)?\s+test\b(?![^;|&\r\n]*--list)') -or
    $cmd -match ($pwPos + $pwEnv + 'node\s+\S*playwright(-core)?[\\/](test[\\/])?cli\.js\s+test\b(?![^;|&\r\n]*--list)') -or
    $cmd -match ($pwPos + $pwEnv + 'pnpm\s+(--filter\s+\S+\s+)?(run\s+)?(a11y:routes|a11y:ibm|e2e:visual:local)\b'))) {
  [Console]::Error.WriteLine('BLOCKED by guard-command hook: Playwright does not run on this machine (brivio ADR-0214).')
  [Console]::Error.WriteLine('Run it on an ephemeral cloud VM instead (report lands in apps/web/playwright-report/):')
  [Console]::Error.WriteLine('    pnpm e2e:cloud [spec ...] [--project=...]              # against https://local.brivio.ro')
  [Console]::Error.WriteLine('    pnpm e2e:cloud --target https://staging.brivio.ro ...  # any origin')
  [Console]::Error.WriteLine('    pnpm e2e:cloud --target vm ...                         # dev server + Postgres on the VM')
  [Console]::Error.WriteLine('    pnpm e2e:cloud --target vm --cmd "pnpm a11y:routes"')
  [Console]::Error.WriteLine('Deliberate one-off local run only if the user asked for it: prefix PW_ALLOW_LOCAL=1.')
  Signal-Blocked 'local playwright run'
  Deny-Exit
}

# Worktrees (policy 2026-09-27): 45 ad-hoc sibling worktrees had piled up in E:\gh
# (brivio-launch-p3-wt-deploy-wt, codai/.deploy-opus-min, ...), each with its own
# multi-GB node_modules, none ever removed. Every worktree must be created by
# ~/.copilot/bin/worktree.ps1 (lands in E:\gh\.wt\<repo>\<name>, recorded, prunable)
# or by deploy-clean.ps1 (pooled slots). `git worktree remove --force` is also
# refused: it follows junctions into their targets (memory 2026-09-21).
# ADR 0001 (2026-10-06): ANY raw `git worktree add` is refused, also inside E:\gh\.wt - only the
# standard slots exist and they are created by agentq lease (unleased ad-hoc trees were deleted live).
if ($cmd -match '\bgit\b[^;|&]*\bworktree\s+add\b' -and $cmd -notmatch '(?i)(worktree|agentq|deploy-clean)\.ps1') {
  [Console]::Error.WriteLine("BLOCKED by guard-command hook: raw 'git worktree add'. Worktrees are fixed, LEASED slots (E:\gh\.wt\<repo>\task-N|release|land, ADR 0001).")
  [Console]::Error.WriteLine("Use:  pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\agentq.ps1`" lease -Purpose '<why>' [-Branch <b>] [-Ref <sha>]   -> prints the slot path + leaseId")
  [Console]::Error.WriteLine("Deploys: deploy-clean.ps1 (release slot). Landing: agentq land -Branch <b> -Onto <dev|main>. Done: agentq unlease -Repo <slot> -LeaseId <id>")
  Deny-Exit
}
if ($cmd -match '\bgit\b[^;|&]*\bworktree\s+remove\b[^;|&]*(--force|-f\b)') {
  [Console]::Error.WriteLine("BLOCKED by guard-command hook: 'git worktree remove --force' follows Windows junctions and deletes their TARGETS (emptied another clone's node_modules, 2026-09-21), and discards uncommitted work.")
  [Console]::Error.WriteLine("Use:  pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\bin\worktree.ps1`" remove -Path <dir>   (refuses dirty/unpushed; rmdir-based, junction-safe)")
  Deny-Exit
}

# Builds: serialise instead of warning. Two turbo/tsc runs in one clone share
# .next, .turbo and *.tsbuildinfo, so a concurrent run corrupts incremental
# state and yields phantom errors the other agent then tries to "fix".
# Measured here: 231 pairs of overlapping sessions in brivio alone.
$isBuild = $cmd -match '\b(pnpm|npm|yarn|npx)\s+(run\s+)?(build|typecheck|test:e2e)\b' -or
           # Workspace-scoped forms are how builds are actually invoked in a
           # monorepo: `pnpm --filter @scope/pkg build`, `pnpm -F web typecheck`.
           # The verb sits after the filter, so the pattern above never matched.
           $cmd -match '\b(pnpm|npm|yarn)\s+(--filter|-F|--workspace|-w)\s+\S+\s+(run\s+)?(build|typecheck)\b' -or
           $cmd -match '\bturbo\s+(run\s+)?build\b' -or
           $cmd -match '\bnext\s+build\b' -or
           $cmd -match '\btsc\s+--noEmit\b' -or
           # Agents invoke the compiler directly to raise the heap:
           #   node --max-old-space-size=8192 node_modules/typescript/lib/tsc.js --noEmit
           # Two of those on apps/web ran concurrently at 8 GB each and killed
           # the extension host with "Worker terminated ... JS heap out of
           # memory". The `tsc --noEmit` pattern above never matched this form.
           $cmd -match 'typescript[/\\]lib[/\\]tsc\.js' -or
           $cmd -match '\bnode\b.*\btsc\.js\b'
# The wrapper invokes the real command, so never intercept the wrapper itself.
$viaWrapper = $cmd -match 'run-build\.ps1|agentq(-cloud)?\.ps1'

# devcloud D19 / DC-037 (2026-10-12): route a plain build to `agentq run -Resource build -Where auto`
# (queued locally, or sent to the repo's warm cloud workspace when the machine is busy / the job is
# slow here). An allow+updatedInput rewrite was tried first and VERIFIED IGNORED by the VS Code agent
# harness in use (the raw command ran unqueued), so this DENIES with the exact command to run
# instead. Only for one simple command (no ; | > & quotes $); AGENTQ_WHERE=local keeps the old
# run-build message below.
if ($isBuild -and -not $viaWrapper -and $env:AGENTQ_WHERE -ne 'local' -and
    $cmd.Trim() -match '^[\w@./:=,+\- ]+$') {
  $aqTool = Join-Path $env:USERPROFILE '.copilot\bin\agentq.ps1'
  if (Test-Path $aqTool) {
    $c = $cmd.Trim()
    $purpose = ('hook: ' + $c); if ($purpose.Length -gt 80) { $purpose = $purpose.Substring(0, 80) }
    $newCmd = "pwsh -NoProfile -File `"$aqTool`" run -Resource build -Where auto -Purpose '$purpose' -- $c"
    [Console]::Error.WriteLine("BLOCKED by guard-command hook: builds run through agentq, which queues them locally or sends them to the repo's warm cloud workspace (-Where auto) when this machine is busy.")
    [Console]::Error.WriteLine("Run exactly:  $newCmd")
    [Console]::Error.WriteLine("Force local: add -Where local (or set `$env:AGENTQ_WHERE='local'); force cloud: -Where cloud.")
    Deny-Exit
  }
}

if ($isBuild -and -not $viaWrapper) {
  $runner = Join-Path $env:USERPROFILE '.copilot\hooks\run-build.ps1'
  $lock = Join-Path (Get-Location) '.copilot-tmp\build.lock'
  try {
    $top = git rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -eq 0 -and $top) { $lock = [IO.Path]::Combine((Get-GuardNativePath "$top"), '.copilot-tmp', 'build.lock') }
  } catch { }

  $busy = $false
  if (Test-Path $lock) {
    try {
      $l = Get-Content $lock -Raw | ConvertFrom-Json
      if ($l.pid -and (Get-Process -Id $l.pid -EA SilentlyContinue)) { $busy = $true }
    } catch { }
  }

  if ($busy) {
    [Console]::Error.WriteLine("BLOCKED by guard-command hook: another session is already running a build in this repo. Starting a second one corrupts shared incremental state (.next/.turbo/tsbuildinfo) for both.")
    [Console]::Error.WriteLine("Check it:  pwsh -NoProfile -File `"$runner`" -Status")
    [Console]::Error.WriteLine("Then either read their log, or wait for it:")
    [Console]::Error.WriteLine("  pwsh -NoProfile -File `"$runner`" -Command '$cmd' -Wait")
    Deny-Exit
  }

  [Console]::Error.WriteLine("BLOCKED by guard-command hook: run builds through the lock wrapper so a concurrent session cannot start a second one mid-flight. It also captures full output to a file, which you and later sessions can re-read instead of rebuilding.")
  [Console]::Error.WriteLine("Use:  pwsh -NoProfile -File `"$runner`" -Command '$cmd'")
  Deny-Exit
}

# ---------------------------------------------------------------------------
# Deploys and release builds run ONLY from a clean tree (user instruction
# 2026-09-21, re-stated 2026-09-22 after an incident). The shared clone is
# never clean by design, and on 2026-09-22 a gateway deploy from it (a) had
# its staged set swept into another agent's commit twice, so the image tag
# named a commit whose content it did not match, and (b) built other agents'
# half-finished files. The rule already existed in three rule files and was
# violated anyway — hence a hard block here.
#
# Allowed only when EITHER
#   - the repo root the command runs in has an empty `git status --porcelain`
#     (a detached deploy worktree / CI checkout), or
#   - the command is the clean-worktree wrapper itself (deploy-clean.ps1), or
#   - the command is a pure read (describe/list/log/status/read/services describe).
# ---------------------------------------------------------------------------
$isDeploy = $cmd -match '\bgcloud\s+run\s+(services\s+(replace|update|deploy)|deploy)\b' -or
            $cmd -match '\bgcloud\s+builds\s+submit\b' -or
            $cmd -match '\bgcloud\s+run\s+jobs\s+(deploy|update|replace|create)\b' -or
            $cmd -match '\bvercel\s+(deploy|--prod|-p)(\s|$)' -or
            $cmd -match '\bvercel\b.*\s--prod\b' -or
            $cmd -match '\bdocker\s+(build|buildx\s+build|push)\b' -or
            $cmd -match '\bfly\s+deploy\b' -or
            $cmd -match '\bwrangler\s+(deploy|publish)\b' -or
            $cmd -match '\bterraform\s+apply\b' -or
            $cmd -match '\bpulumi\s+up\b' -or
            $cmd -match '\bcargo\s+(tauri\s+build|publish)\b' -or
            $cmd -match '\bnpm\s+publish\b|\bpnpm\s+publish\b' -or
            $cmd -match '\btwine\s+upload\b|\bhatch\s+publish\b' -or
            $cmd -match '\bgradlew?\b.*\b(assembleRelease|bundleRelease|publish)\b' -or
            # Repo deploy scripts: anything under scripts/ops named deploy-*.ps1
            # EXCEPT the clean-worktree wrapper.
            ($cmd -match 'scripts[\\/]ops[\\/]deploy-[a-z0-9-]+\.ps1' -and $cmd -notmatch 'deploy-clean\.ps1')
$viaCleanWrapper = $cmd -match 'deploy-clean\.ps1'

if ($isDeploy -and -not $viaCleanWrapper) {
  $dirty = $null
  try {
    $top = git rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -eq 0 -and $top) {
      $dirty = git -C $top status --porcelain --untracked-files=normal 2>$null
    }
  } catch { }
  # Not a git repo → nothing to protect (e.g. terraform in a scratch dir).
  if ($null -ne $dirty -and @($dirty | Where-Object { $_ }).Count -gt 0) {
    $n = @($dirty | Where-Object { $_ }).Count
    $wrapper = Join-Path $env:USERPROFILE '.copilot\hooks\deploy-clean.ps1'
    [Console]::Error.WriteLine("BLOCKED by guard-command hook: deploy/release from a DIRTY tree ($n changed/untracked paths). A deploy image must be built from a detached worktree at an exact commit, or the tag names content it does not contain and ships other agents' half-finished files (incident 2026-09-22).")
    [Console]::Error.WriteLine("Use the clean-worktree wrapper (commit first; it deploys HEAD by default):")
    [Console]::Error.WriteLine("  pwsh -NoProfile -File `"$wrapper`" -Command '$cmd'")
    [Console]::Error.WriteLine("  pwsh -NoProfile -File `"$wrapper`" -Ref <sha> -Command '<deploy command>'")
    Deny-Exit
  }
}

# ------------------------------------------------------------- formatters --
# 2026-11-24 (owner: "se intampla in multe repo-uri ... rezolva corect sa nu se mai intample").
# An agent that runs a formatter over files it did not write rewrites the WHOLE file in that
# formatter's settings - and when the repo declares NO config for it, those are the tool's
# DEFAULTS: a foreign style. Measured on this machine: brivio has `"prettier": "catalog:"` plus a
# `format` script and no prettier config anywhere, and 40 of 40 randomly sampled brivio .tsx files
# FAIL `prettier --check` -> a single `prettier --write <file>` rewrites it end to end (2026-11-24:
# 705 lines, recoverable byte-exact only because HEAD == origin/dev; with uncommitted edits in that
# file there is no such recovery - git holds the pre-edit blob, not the agent's work).
# A config that EXISTS is a different matter: the formatter then applies the repo's own settings,
# which is exactly what the repo's pre-commit/lint-staged path does anyway - allowed (with a note).
# The repo's own `pnpm format` is the same trap and is judged too, because it shells out to the
# same binary with the same missing config.
#
# TWO classes, because the config conventions differ (2026-11-24, same ticket):
#  - STRICT (prettier/eslint/biome/dprint/oxfmt/clang-format): these have a config file every repo
#    that uses them is expected to own, and their defaults differ wildly from repo style -> REFUSE.
#  - SOFT (rustfmt/gofmt/ktlint: either no config file exists at all, or it is optional, and the
#    tool's defaults ARE the community style) -> WARN. A refusal there would block normal work
#    (`cargo fmt` in a Rust repo that is already rustfmt-clean, `gofmt -w` anywhere).
# Which formatter, and does this invocation WRITE? (check-only runs are always safe)
$fmtTool = $null; $fmtWrites = $false
if ($cmd -match '(?i)\bprettier\b') { $fmtTool = 'prettier'; $fmtWrites = ($cmd -match '(?i)(--write|-w\b)') }
elseif ($cmd -match '(?i)\bdprint\b') { $fmtTool = 'dprint'; $fmtWrites = ($cmd -match '(?i)\bdprint\b[^;|&]*\bfmt\b') }
elseif ($cmd -match '(?i)\bbiome\b') { $fmtTool = 'biome'; $fmtWrites = ($cmd -match '(?i)\bbiome\b[^;|&]*\bformat\b[^;|&]*--write\b') }
elseif ($cmd -match '(?i)\boxfmt\b') { $fmtTool = 'oxfmt'; $fmtWrites = $true }
elseif ($cmd -match '(?i)\bclang-format\b') { $fmtTool = 'clang-format'; $fmtWrites = ($cmd -match '(?i)(\s-i\b|--in-place)') }
elseif ($cmd -match '(?i)\beslint\b') { $fmtTool = 'eslint'; $fmtWrites = ($cmd -match '(?i)--fix\b') }
# Python / Godot / Swift (2026-11-25, same rule): their DEFAULTS are the community style, so they
# stay SOFT (warning, never a refusal) - but they must be RECOGNISED, or the blast-radius note and
# the cross-checkout "mixture tell" below never fire for them either.
# `black` is an ordinary English word, so it needs a stricter boundary than \b: `node black.mjs`
# must not be judged as the formatter.
elseif ($cmd -match '(?i)\bruff\b') { $fmtTool = 'ruff'; $fmtWrites = ($cmd -match '(?i)\bruff\b[^;|&]*\bformat\b') }
elseif ($cmd -match '(?i)(^|[\s;&|\\/])black(\.exe|\.cmd)?(\s|$)') { $fmtTool = 'black'; $fmtWrites = ($cmd -notmatch '(?i)(--check|--diff)') }
elseif ($cmd -match '(?i)\bgdformat\b') { $fmtTool = 'gdformat'; $fmtWrites = ($cmd -notmatch '(?i)(--check|--diff)') }
elseif ($cmd -match '(?i)\bswiftformat\b') { $fmtTool = 'swiftformat'; $fmtWrites = ($cmd -notmatch '(?i)(--lint|--dryrun)') }
# rustfmt writes in place UNLESS --check; `cargo fmt` always writes (and takes OPTIONS after `--`).
elseif ($cmd -match '(?i)\bcargo\s+fmt\b') { $fmtTool = 'rustfmt'; $fmtWrites = ($cmd -notmatch '(?i)--check') }
elseif ($cmd -match '(?i)\brustfmt\b') { $fmtTool = 'rustfmt'; $fmtWrites = ($cmd -notmatch '(?i)--check') }
elseif ($cmd -match '(?i)\bgofmt\b') { $fmtTool = 'gofmt'; $fmtWrites = ($cmd -match '(?i)(\s-w\b|--write\b)') }
elseif ($cmd -match '(?i)\bzig\s+fmt\b') { $fmtTool = 'zigfmt'; $fmtWrites = $true }
elseif ($cmd -match '(?i)\bktlint\b') { $fmtTool = 'ktlint'; $fmtWrites = ($cmd -match '(?i)(\s-F\b|--format\b)') }
elseif ($cmd -match '(?i)\bktfmt\b') { $fmtTool = 'ktlint'; $fmtWrites = $true }
elseif ($cmd -match '(?i)\b(pnpm|npm|yarn|bun)\b[^;|&]*\b(run\s+)?(format|fmt|lint:fix)\b') { $fmtTool = 'repo-script'; $fmtWrites = $true }

if ($fmtTool -and $fmtWrites) {
  # The cwd of the terminal hosting the call decides which repo is about to be rewritten.
  $fmtCwd = "$($payload.cwd)"
  if (-not $fmtCwd -or -not (Test-Path -LiteralPath $fmtCwd)) { $fmtCwd = (Get-Location).Path }
  $fmtRepo = $null
  try {
    $top = @(& git -C $fmtCwd rev-parse --show-toplevel 2>$null)
    if ($LASTEXITCODE -eq 0 -and $top.Count -and "$($top[0])".Trim()) { $fmtRepo = Get-GuardNativePath ("$($top[0])".Trim()) }
  } catch { }
  if ($fmtRepo) {
    # The repo's own formatter entry point. Two uses: it names the real tool when the command is
    # `pnpm format` (read the script, not the verb), and it is what a refusal POINTS AT when the
    # command was the bare tool (2026-11-25) - the script carries the arguments the repo's style
    # needs, which a hand-typed `prettier --write` does not.
    $fmtScript = ''
    $fmtWasRepoScript = ($fmtTool -eq 'repo-script')
    try {
      $pj = Join-Path $fmtRepo 'package.json'
      if (Test-Path -LiteralPath $pj) {
        $pjText = [IO.File]::ReadAllText($pj)
        if ($pjText -match '(?i)"(?:format|fmt|lint:fix)"\s*:\s*"([^"]{0,400})"') { $fmtScript = $Matches[1] }
      }
    } catch { }
    # An EXPLICIT --config/--config-file means the settings ARE stated, so the config-FILE convention
    # this rule rests on cannot be "missing" (false-positive fix 2026-11-25). Two sources: the repo's
    # own script, and the COMMAND itself - item (4) of the refusal tells the agent to state the style
    # inline, so an inline statement must be honoured, or the advice is a lie.
    $fmtExplicitConfig = ($cmd -match '(?i)--config(?:-file)?[=\s]') -or ($fmtScript -match '(?i)--config(?:-file)?[=\s]')
    if ($fmtWasRepoScript) {
      if ($fmtScript -match '(?i)\bprettier\b') { $fmtTool = 'prettier' }
      elseif ($fmtScript -match '(?i)\bbiome\b') { $fmtTool = 'biome' }
      elseif ($fmtScript -match '(?i)\bdprint\b') { $fmtTool = 'dprint' }
      elseif ($fmtScript -match '(?i)\boxfmt\b') { $fmtTool = 'oxfmt' }
      elseif ($fmtScript -match '(?i)\beslint\b') { $fmtTool = 'eslint' }
      elseif ($fmtScript -match '(?i)\bruff\b') { $fmtTool = 'ruff' }
      elseif ($fmtScript -match '(?i)(^|[\s;&|\\/])black(\.exe|\.cmd)?(\s|$)') { $fmtTool = 'black' }
      else { $fmtTool = '' }   # a script we cannot attribute - nothing to judge here
    }
    if ($fmtTool) {
      # Named paths: which directories are about to be written, and the "mixture tell" of the
      # cross-checkout trap (`[error] No files matching the pattern: apps/...` next to a success
      # line, memory 2026-11-23 - relative paths resolve against the TERMINAL cwd, so they land in
      # whichever clone the terminal sits in).
      $fmtDirs = @($fmtRepo); $miss = @(); $fmtFiles = @()
      foreach ($m in [regex]::Matches($cmd, '(?i)([A-Za-z0-9_][A-Za-z0-9_.\-]*[\\/][A-Za-z0-9_*?.\-\\/]*\.(ts|tsx|js|jsx|mjs|cjs|json|jsonc|md|mdx|css|scss|sass|less|py|sql|kt|kts|rs|go|rb|php|vue|svelte|yml|yaml|html))')) {
        $n = $m.Value
        if ($n -match '[*?]') { continue }
        $abs = if ([IO.Path]::IsPathRooted($n)) { $n } else { Join-Path $fmtCwd $n }
        if (Test-Path -LiteralPath $abs) {
          $fmtFiles += $abs
          $dd = Split-Path -Parent $abs
          if ($dd -and $dd.StartsWith($fmtRepo, [StringComparison]::OrdinalIgnoreCase)) { $fmtDirs += $dd }
        } else { $miss += $n }
      }
      # Name what the agent is about to touch, and the repo's OWN entry point when it has one:
      # "run the repo's script" is only actionable if the script text is shown (idea 2026-11-25).
      $fileHint = ''
      if ($fmtFiles.Count) {
        $names = @($fmtFiles | ForEach-Object { Split-Path $_ -Leaf })
        $show = @($names | Select-Object -First 5) -join ', '
        $more = ''
        if ($names.Count -gt 5) { $more = " (+$($names.Count - 5) more)" }
        $fileHint = " Files this command names: $show$more."
      }
      if (-not $script:FmtLibTried) {
        $script:FmtLibTried = $true
        try { if (Test-Path -LiteralPath $fmtLib) { . $fmtLib; $script:FmtLibLoaded = $true } } catch { }
        if (-not $script:FmtLibLoaded) { . $script:FmtStubs }
      }
      $fmtCfg = $false
      foreach ($dd in ($fmtDirs | Select-Object -Unique)) {
        if (Test-FormatterConfigured -start $dd -stop $fmtRepo -kind $fmtTool) { $fmtCfg = $true; break }
      }
      # A repo that names its config explicitly cannot be missing one (false-positive fix 2026-11-25).
      if ($fmtExplicitConfig) { $fmtCfg = $true }
      if (-not $fmtCfg) {
        $fmtStrict = $fmtTool -in 'prettier', 'eslint', 'biome', 'dprint', 'oxfmt', 'clang-format'
        # Owner allow-list, machine-local (2026-11-25): the owner has decided this repo's default IS
        # its style. Deliberately a file outside every repo, so no repo needs a change and no agent
        # can add an entry for itself.
        $fmtAllowed = Test-FormatterRepoAllowed $fmtRepo
        $scriptHint = ''
        if ($fmtScript) { $scriptHint = ' The repo already owns an entry point: [' + $fmtScript + '] (package.json scripts.format|fmt|lint:fix) - read the arguments it passes, they ARE the repo style.' }
        $what = 'BLOCKED by guard-command hook'
        if (-not $fmtStrict) { $what = 'WARNING (guard-command)' }
        if ($fmtAllowed) {
          [Console]::Error.WriteLine("NOTE (guard-command): $fmtRepo is listed in the owner's formatter-allow.json, so the missing-$fmtTool-config refusal is skipped here.$fileHint Audited in ~/.codai/guard/formatter.jsonl.")
          Add-FormatterAudit -event 'allowed-by-repo-list' -repo $fmtRepo -tool $fmtTool -detail $cmd
        } else {
        Add-FormatterAudit -event 'denied' -repo $fmtRepo -tool $fmtTool -detail $cmd
        [Console]::Error.WriteLine("$what`: $fmtRepo declares NO $fmtTool config, so '$cmd' runs the formatter with its DEFAULT settings and can rewrite whole files in a style the repo does not use.$fileHint Measured 2026-11-24: brivio has no prettier config and 40/40 sampled .tsx files fail `prettier --check` -> one --write touched 705 lines. Recovering by blob is possible ONLY while HEAD == origin/dev; with uncommitted edits in that file the agent's own work is what a restore destroys.")
        [Console]::Error.WriteLine("Do instead: (1) fix only the lines you changed, by hand - a formatting gate that wants the whole file reformatted is a repo decision, not yours; (2) if the repo DOES own a config (it may live in the app package, not the root), run the repo's own script and read `git diff --stat` before keeping it; (3) if formatting really is the task, add/confirm a config that states the repo's real style FIRST, then format in a separate commit; (4) if your command already states the style (an explicit --config <file>), the rule does not apply and it is allowed. Deliberate one-off: type the command yourself in a terminal (hooks do not see the user's own shell).$scriptHint")
        if ($fmtStrict) {
          # HARD: this deny must not be downgraded to "WARNING (allowed)" (D-40 soft path would do
          # exactly that, and the 2026-11-18 shared-clone lesson is that a downgraded refusal is a
          # refusal that does not happen). The escape is not an agent marker - the user types the
          # command himself if a repo-wide reformat is really wanted.
          Deny-Exit -HardBlock -HardBlockNote 'a formatter with no repo config rewrites whole files in a foreign style; with uncommitted edits in that file, the agent work is what a restore destroys'
        } else {
          # gofmt/rustfmt/ktlint: the defaults ARE the community style and a config is optional or
          # nonexistent, so a refusal would block normal work. Advisory only - but say WHY, so the
          # agent checks `git diff --stat` before keeping a whole-file rewrite.
          [Console]::Error.WriteLine("WARNING (guard-command): $fmtTool is not refused for this reason ($fmtTool has no config file, or its defaults are the community style), but confirm the blast radius: run it on the file you are editing, then read `git diff --stat` - if it reformats lines you never touched, keep only your own hunks.")
        }
      }
      }
      if ($miss.Count) {
        [Console]::Error.WriteLine("WARNING (guard-command): $($miss.Count) name(s) in this command do not exist under the cwd repo $fmtRepo - e.g. '$($miss[0])'. That mixture (some paths resolve, some 'No files matching the pattern') is the cross-checkout trap: relative paths resolve against the TERMINAL cwd, so the formatter is about to rewrite files in whichever clone that terminal sits in (2026-11-23: a prettier run from a clone rewrote the SHARED clone's files). Use absolute paths, or cd into the repo that owns them.")
      } elseif ($fmtTool -in 'prettier', 'eslint', 'biome', 'dprint', 'oxfmt') {
        [Console]::Error.WriteLine("NOTE (guard-command): '$cmd' rewrites files with $fmtTool.$fileHint It found a config, so it uses the repo's settings - check `git diff --stat` right after: if it reformats lines you never touched, restore those hunks and keep only your change.")
      }
    }
  }
}
# Not dangerous alone, but destructive to OTHER concurrent sessions sharing this
# clone. Warn and let it through: the agent sees the note and can coordinate.
$warn = [ordered]@{
  '\b(pnpm|npm|yarn)\s+(install|i|ci)(\s|$)' = 'This rewrites node_modules under any other session currently building or testing. Confirm nobody else is mid-run.'
  '\b(db:push|db:migrate|drizzle-kit\s+push|prisma\s+migrate)' = 'Schema change on a DB another session may be querying. Coordinate before running.'
  '\b(taskkill|Stop-Process|pkill)\b'        = 'You may be killing a dev server or watcher another session started. Verify the PID is yours.'
  '\bpnpm\s+(clean|--filter\s+\S+\s+clean)'  = 'Deleting build output another session may be using.'
}

foreach ($pat in $warn.Keys) {
  if ($cmd -match $pat) {
    [Console]::Error.WriteLine("WARNING (guard-command): $($warn[$pat])")
    break
  }
}

# ------------------------------------------------------------------ writes --
# Targeted edits (apply_patch / replace_string) are safe: they fail loudly on a
# stale anchor instead of silently discarding. Only whole-file writes clobber.
if ($tool -notmatch 'create_file|createFile|write_file|writeFile|WriteAllLines|create_new') { Flush-Stderr; exit 0 }

$path = $null
foreach ($p in 'filePath', 'path', 'file', 'uri') {
  if ($payload.PSObject.Properties.Name -contains $p -and $payload.$p) { $path = "$($payload.$p)"; break }
}
foreach ($container in $payload.tool_input, $payload.toolInput) {
  if ($path -or -not $container) { continue }
  foreach ($p in 'filePath', 'path', 'file', 'uri') {
    if ($container.PSObject.Properties.Name -contains $p -and $container.$p) {
      $path = "$($container.$p)"; break
    }
  }
}
if (-not $path) { Flush-Stderr; exit 0 }

$path = $path -replace '^file:///', '' -replace '/', '\'
# Creating a genuinely new file cannot clobber anything.
if (-not (Test-Path $path)) { Flush-Stderr; exit 0 }

$WindowMin = 15
$leaf = Split-Path $path -Leaf
$parent = Split-Path (Split-Path $path -Parent) -Leaf
$needle = if ($parent) { "%$parent%$leaf" } else { "%$leaf" }
$mine = if ($env:COPILOT_SESSION_ID) { $env:COPILOT_SESSION_ID } else { $env:COPILOT_AGENT_SESSION_ID }

$stores = @()
Get-ChildItem (Join-Path $HOME 'VS Code Insiders Profiles') -Directory -EA SilentlyContinue | ForEach-Object {
  $p = "$($_.FullName)\User\globalStorage\github.copilot-chat\session-store.db"
  if (Test-Path $p) { $stores += [pscustomobject]@{ Name = $_.Name; Path = $p } }
}
$d = "$env:APPDATA\Code - Insiders\User\globalStorage\github.copilot-chat\session-store.db"
if (Test-Path $d) { $stores += [pscustomobject]@{ Name = 'DEFAULT'; Path = $d } }

$owners = @()
foreach ($s in $stores) {
  $tmp = Join-Path (Get-GuardTemp) "gw_$($s.Name).db"
  try {
    Copy-Item $s.Path $tmp -Force -EA Stop
    # Recent writes live in the WAL; without it the newest rows are invisible,
    # which is exactly the window this hook cares about.
    foreach ($ext in '-wal', '-shm') {
      if (Test-Path "$($s.Path)$ext") { Copy-Item "$($s.Path)$ext" "$tmp$ext" -Force -EA SilentlyContinue }
    }
  } catch { continue }

  # datetime() on both sides: updated_at is '...T..Z' while datetime('now')
  # yields '... ...', and 'T' sorts after a space, so raw comparison is always true.
  $sql = @"
SELECT s.id, s.updated_at, COALESCE(s.agent_name,'?')
FROM session_files sf JOIN sessions s ON s.id = sf.session_id
WHERE sf.file_path LIKE '$needle'
  AND datetime(s.updated_at) > datetime('now','-$WindowMin minutes')
ORDER BY s.updated_at DESC;
"@
  foreach ($r in (sqlite3 -separator '|' $tmp "$sql" 2>$null)) {
    if (-not $r) { continue }
    $f = $r -split '\|'
    if ($mine -and $f[0] -eq $mine) { continue }
    $owners += [pscustomobject]@{
      Profile = $s.Name
      Session = $f[0].Substring(0, [Math]::Min(8, $f[0].Length))
      Updated = $f[1]
      Agent   = if ($f.Count -gt 2) { $f[2] } else { '?' }
    }
  }
  Remove-Item $tmp, "$tmp-wal", "$tmp-shm" -Force -EA SilentlyContinue
}

if (-not $owners) { Flush-Stderr; exit 0 }

$top = $owners | Sort-Object Updated -Descending | Select-Object -First 1
[Console]::Error.WriteLine("BLOCKED by guard-write hook: another session edited '$leaf' in the last $WindowMin minutes. A whole-file write would silently discard their work -- this is how the CHANGELOG incident started.")
[Console]::Error.WriteLine("  session $($top.Session)  profile $($top.Profile)  agent $($top.Agent)  last active $($top.Updated) UTC")
[Console]::Error.WriteLine("Do this instead:")
[Console]::Error.WriteLine("  1. Re-read the file NOW -- it is not what you last saw.")
[Console]::Error.WriteLine("  2. Apply a targeted edit (apply_patch / replace_string) so a stale anchor fails loudly instead of overwriting.")
[Console]::Error.WriteLine("  3. Confirm ownership: pwsh -NoProfile -File `"$env:USERPROFILE\.copilot\hooks\who-owns-file.ps1`" -Path `"$path`"")
try {
  New-Item -ItemType Directory -Force -Path $script:DeniedDir | Out-Null
  [IO.File]::WriteAllText((Join-Path $script:DeniedDir ([guid]::NewGuid().ToString('n') + '.txt')), $path)
} catch { }
Deny-Exit
