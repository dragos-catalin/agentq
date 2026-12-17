# Tests for ps/hooks/user-prompt-resume.ps1 (the UserPromptSubmit resume hook), spawned EXACTLY as
# VS Code does: powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command <script>
# (extension.js J8a, the same form test-hook-pre.ps1 uses).
#
# The hook must re-inject ONLY what THIS CHAT recorded: its own plan record (a plan whose sessionId
# names this chat, as the full id or an 8+ char prefix) and its own handoff note (the note its plan
# points at, else its own auto-captured `*-auto-handoff-<chat8>.md`). It must be SILENT (exit 0, no
# output) for every other prompt, when nothing of this chat exists, and for a malformed/empty
# payload. Until 2026-12-17 it injected the NEWEST note and the NEWEST plan of the WORKSPACE, so with
# several chats in one workspace "continue" resumed a SIBLING chat's task (owner report). The
# sibling-newness cases below are the regression pins for that defect: a resume hook that injects
# another chat's work is worse than no hook at all.
#
# Hermetic: APPDATA is redirected to a throwaway workspaceStorage (the hook resolves the TEMP
# workspace's handoff directory) and AGENTQ_HOME to a throwaway agentq state dir (the plan cases
# cannot see the real machine's plans). CODAI_STOP_STATE_DIR is set so the fleet-stop branch no-ops.
# Nothing outside %TEMP% is read or written.
#
# Non-vacuous by construction: TWO deliberate MUTATIONS run the hook from a temp copy -- (1) drop the
# chat filter on plans, (2) drop the chat filter on notes -- and in both the sibling sentinel MUST
# reappear, i.e. the ownership assertions above are exactly what turns red when the check is removed.
# Exit 1 on any failure.
param([string]$Hook)
$fail = 0
$installed = Join-Path $PSScriptRoot 'user-prompt-resume.ps1'
if (-not $Hook) {
  if (Test-Path -LiteralPath $installed) { $Hook = $installed }
  else { $Hook = Join-Path $PSScriptRoot '..\hooks\user-prompt-resume.ps1' }
}
$Hook = (Resolve-Path -LiteralPath $Hook).Path
Write-Host "  hook: $Hook"

function Ok([bool]$c, [string]$name, [string]$detail = '') {
  if ($c) { Write-Host "  ok    $name" } else { Write-Host "  FAIL  $name  $detail" -ForegroundColor Red; $script:fail++ }
}

# --- throwaway APPDATA: Code - Insiders\User\workspaceStorage\<guid>\workspace.json + memory-tool ---
$store = Join-Path $env:TEMP ("upr-store-{0}" -f [guid]::NewGuid().ToString('N'))
$ws = Join-Path $env:TEMP ("upr-ws-{0}" -f [guid]::NewGuid().ToString('N'))
$wsStorage = Join-Path $store 'Code - Insiders\User\workspaceStorage'
$wsEntry = Join-Path $wsStorage ([guid]::NewGuid().ToString('N'))
$handoffDir = Join-Path $wsEntry 'GitHub.copilot-chat\memory-tool\memories\repo\handoffs'
$null = New-Item -ItemType Directory -Force -Path $wsEntry, $ws | Out-Null
$want = ($ws -replace '\\', '/').TrimEnd('/')
[IO.File]::WriteAllText((Join-Path $wsEntry 'workspace.json'), (@{ folder = "file:///$want" } | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))

$oldAppData = $env:APPDATA
$env:APPDATA = $store

# The hook resolves the agentq state dir exactly as tools/track.mjs does: $env:AGENTQ_HOME else
# ~/.codai/coord. Redirect it to the throwaway store so the plan cases are hermetic.
$state = Join-Path $store 'agentq-state'
$chats = Join-Path $state 'chats'
$oldAqHome = $env:AGENTQ_HOME
$env:AGENTQ_HOME = $state
# The fleet-stop latch must not fire from the real machine; the hook skips its branch entirely when
# this is set (and its lib/ is not present beside a temp copy anyway).
$oldStopDir = $env:CODAI_STOP_STATE_DIR
$env:CODAI_STOP_STATE_DIR = Join-Path $store 'stop-state'
$oldNoCost = $env:AGENTQ_NO_HOOK_COST
$env:AGENTQ_NO_HOOK_COST = '1'

# MY chat id and the id of a SIBLING chat of the same workspace (both uuid-shaped, like the payload).
$MY = 'aaaa1111-2222-4333-8444-555566667777'

function Invoke-HookFile([string]$hookPath, [string]$stdin) {
  $tmp = Join-Path $env:TEMP ("upr-in-{0}.json" -f [guid]::NewGuid().ToString('N'))
  $text = if ($null -eq $stdin) { '' } else { $stdin }
  [IO.File]::WriteAllText($tmp, $text, [Text.UTF8Encoding]::new($false))
  # stdout is read as raw UTF-8 bytes: that is what the harness receives.
  $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', "/d /c `"powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command $hookPath < `"$tmp`" 2>NUL`"")
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
  $pr = [Diagnostics.Process]::Start($psi); $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  [pscustomobject]@{ Out = $o; Rc = $pr.ExitCode }
}
function Invoke-Hook([string]$stdin) { Invoke-HookFile $Hook $stdin }
function Payload([string]$prompt, [string]$sid = $MY) {
  @{ hook_event_name = 'UserPromptSubmit'; session_id = $sid; cwd = $ws; prompt = $prompt } | ConvertTo-Json -Compress -Depth 5
}
function Silent([string]$name, [pscustomobject]$r) {
  Ok (($r.Rc -eq 0) -and (-not ("$($r.Out)".Trim()))) $name "rc=$($r.Rc) out=$("$($r.Out)".Trim())"
}
function Injects([string]$name, [pscustomobject]$r, [string]$mustMatch, [string]$mustNotMatch = '') {
  $good = ($r.Rc -eq 0) -and ("$($r.Out)" -match '"hookEventName":"UserPromptSubmit"') -and ("$($r.Out)" -match '"additionalContext"')
  if ($mustMatch) { $good = $good -and ("$($r.Out)" -match [regex]::Escape($mustMatch)) }
  if ($mustNotMatch) { $good = $good -and ("$($r.Out)" -notmatch [regex]::Escape($mustNotMatch)) }
  Ok $good $name "rc=$($r.Rc) out=$("$($r.Out)".Trim())"
}
function WriteNote([string]$name, [string]$body, [int]$AgeMinutes) {
  $path = Join-Path $handoffDir $name
  [IO.File]::WriteAllText($path, $body, [Text.UTF8Encoding]::new($false))
  [IO.File]::SetLastWriteTimeUtc($path, [DateTime]::UtcNow.AddMinutes(-$AgeMinutes))
}
function WritePlan([string]$key, [string]$goal, [string]$updatedAt, [string]$handoffPath = '') {
  $plan = @{ version = 1; sessionId = $key; goal = $goal; next = @(@{ title = 'step-one'; status = 'todo' }); updatedAt = $updatedAt }
  if ($handoffPath) { $plan.handoffPath = $handoffPath }
  [IO.File]::WriteAllText((Join-Path $chats "$key.plan.json"), ($plan | ConvertTo-Json -Compress -Depth 6), [Text.UTF8Encoding]::new($false))
}
# The mutation harness: run the hook from a temp copy with ONE exact replacement (the removed
# ownership check). Fail-closed: a missing or non-unique anchor is a test failure, not a skip.
function Invoke-MutatedHook([string]$from, [string]$to) {
  $src = [IO.File]::ReadAllText($Hook)
  $hits = ([regex]::Matches($src, [regex]::Escape($from))).Count
  if ($hits -ne 1) { Ok $false 'mutation anchor is unique' "found $hits occurrence(s) of [$from]"; return $null }
  $mut = $src.Replace($from, $to)
  if ($mut -ceq $src) { Ok $false 'mutation changes the source' ''; return $null }
  $file = Join-Path $env:TEMP ("upr-mut-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($file, $mut, [Text.UTF8Encoding]::new($false))
  $r = Invoke-HookFile $file (Payload 'continue')
  Remove-Item $file -Force -ErrorAction SilentlyContinue
  return $r
}

try {
  # --- case: a matching prompt with NO handoffs directory yet -> silent ---
  Silent 'matching prompt with no handoffs directory is silent' (Invoke-Hook (Payload 'continue'))

  # --- seed notes: a SIBLING's newest note, a SIBLING's newest auto-handoff, and MY OWN auto-handoff
  # (deliberately OLDER than both sibling notes: ownership, not recency, must decide) ---
  $null = New-Item -ItemType Directory -Force -Path $handoffDir, $chats | Out-Null
  WriteNote '2026-01-01-sibling-old.md'           "# SIBLING OLD`nSIBLING-OLD-SENTINEL"    300
  WriteNote '2026-12-17-sibling-new.md'           "# SIBLING NEW`nSIBLING-NEW-SENTINEL"      1
  WriteNote '2026-12-17-auto-handoff-bbbb2222.md' "# SIBLING AUTO`nOTHER-AUTO-SENTINEL"     0
  WriteNote '2026-12-17-auto-handoff-aaaa1111.md' "# MY AUTO`nMY-AUTO-SENTINEL"           10

  # --- the resume words inject MY OWN auto-handoff and NONE of the newer sibling notes ---
  Injects 'matching prompt injects this chat own auto-handoff' (Invoke-Hook (Payload 'continue')) 'MY-AUTO-SENTINEL' 'SIBLING-NEW-SENTINEL'
  Injects 'the newer sibling note is NOT injected' (Invoke-Hook (Payload 'continue')) 'MY-AUTO-SENTINEL' 'OTHER-AUTO-SENTINEL'
  Injects 'the older sibling note is NOT injected' (Invoke-Hook (Payload 'continue')) 'MY-AUTO-SENTINEL' 'SIBLING-OLD-SENTINEL'
  # The Romanian diacritic resume word is built by CODE POINT so this file stays pure ASCII; plus case
  # folding and whitespace trimming.
  $roCont = 'Continu' + [char]0x0103
  Injects 'a Romanian diacritic resume word matches too' (Invoke-Hook (Payload $roCont)) 'MY-AUTO-SENTINEL'
  Injects 'case does not matter' (Invoke-Hook (Payload 'DONE')) 'MY-AUTO-SENTINEL'
  Injects 'surrounding whitespace is trimmed before matching' (Invoke-Hook (Payload '  gata  ')) 'MY-AUTO-SENTINEL'

  # --- plan cases: the hook also injects THIS CHAT's session plan (state dir redirected above) ---
  # (a) no plan at all -> the note alone, and nothing about a plan.
  $noPlan = Invoke-Hook (Payload 'continue')
  Injects 'with no plan the note is injected and nothing about a plan appears' $noPlan 'MY-AUTO-SENTINEL' 'session plan'
  $baseOut = "$($noPlan.Out)"

  # (b) a plan owned by a SIBLING chat (same workspace, newer than anything of mine) must be IGNORED:
  # adding it leaves the output byte-identical, so "continue" can never resume the sibling's goal.
  WritePlan 'bbbb2222' 'SIBLING-GOAL-SENTINEL' '2030-01-01T00:00:00.000Z' (Join-Path $handoffDir '2026-12-17-sibling-new.md')
  $withSibling = Invoke-Hook (Payload 'continue')
  Injects 'a plan owned by a sibling chat is ignored, not injected' $withSibling 'MY-AUTO-SENTINEL' 'SIBLING-GOAL-SENTINEL'
  Ok ("$($withSibling.Out)" -ceq $baseOut) 'a sibling plan leaves the output byte-identical to no-plan' ''

  # (c) a legacy `term-<pid>` window-session plan is NOT a chat id either: unattributable, so ignored.
  WritePlan 'term-1' 'WINDOW-GOAL-SENTINEL' '2030-01-01T00:00:00.000Z' (Join-Path $handoffDir '2026-12-17-sibling-new.md')
  $withTerm = Invoke-Hook (Payload 'continue')
  Injects 'a legacy term-<pid> plan is ignored' $withTerm 'MY-AUTO-SENTINEL' 'WINDOW-GOAL-SENTINEL'
  Ok ("$($withTerm.Out)" -ceq $baseOut) 'a term-<pid> plan leaves the output byte-identical to no-plan' ''
  Remove-Item (Join-Path $chats 'term-1.plan.json'), (Join-Path $chats 'bbbb2222.plan.json') -Force -ErrorAction SilentlyContinue

  # (d) MY plan keyed by the 8-hex prefix is injected before the note, and its pointed-at note REPLACES
  # the auto-handoff (the plan is the more specific record of what this chat decided).
  WriteNote '2026-12-17-my-plan-note.md' "# MY PLAN NOTE`nMY-PLAN-NOTE-SENTINEL" 5
  $myNote = Join-Path $handoffDir '2026-12-17-my-plan-note.md'
  WritePlan 'aaaa1111' 'MY-GOAL-SENTINEL' '2026-06-01T00:00:00.000Z' $myNote
  $withPlan = Invoke-Hook (Payload 'continue')
  Injects 'a plan owned by this chat is injected' $withPlan 'MY-GOAL-SENTINEL' 'SIBLING-GOAL-SENTINEL'
  Injects 'the injected plan carries a next[] step with its status' $withPlan 'step-one [todo]'
  Injects 'the injected plan names itself by session id' $withPlan 'aaaa1111'
  Injects 'the injected plan carries its handoff path' $withPlan 'handoff:'
  Injects 'the note the plan points at is injected alongside it' $withPlan 'MY-PLAN-NOTE-SENTINEL' 'MY-AUTO-SENTINEL'

  # (e) the FULL chat id as the plan key is accepted too, and among MY plans the newest updatedAt wins.
  WritePlan $MY 'MY-FULLID-GOAL-SENTINEL' '2024-01-01T00:00:00.000Z' $myNote
  WritePlan 'aaaa1111' 'MY-NEWEST-GOAL-SENTINEL' '2026-06-01T00:00:00.000Z' $myNote
  $newest = Invoke-Hook (Payload 'continue')
  Injects 'the newest of my own plans wins' $newest 'MY-NEWEST-GOAL-SENTINEL' 'MY-FULLID-GOAL-SENTINEL'
  Remove-Item (Join-Path $chats "$MY.plan.json") -Force -ErrorAction SilentlyContinue

  # (f) a malformed plan of mine is ignored (no error), and the note falls back to my auto-handoff.
  [IO.File]::WriteAllText((Join-Path $chats 'aaaa1111.plan.json'), '{ this is not json', [Text.UTF8Encoding]::new($false))
  $badPlan = Invoke-Hook (Payload 'continue')
  Injects 'a malformed plan is ignored and my auto-handoff is injected' $badPlan 'MY-AUTO-SENTINEL' 'MY-PLAN-NOTE-SENTINEL'
  Ok ("$($badPlan.Out)" -ceq $baseOut) 'a malformed plan leaves the output byte-identical to no-plan' ''

  # (g) my plan with a handoffPath that does not exist: the plan is still injected, the note falls
  # back to my auto-handoff.
  WritePlan 'aaaa1111' 'MY-GOAL-SENTINEL' '2026-06-01T00:00:00.000Z' (Join-Path $handoffDir 'no-such-note.md')
  $dangling = Invoke-Hook (Payload 'continue')
  Injects 'a dangling handoffPath still injects my plan' $dangling 'MY-GOAL-SENTINEL'
  Injects 'a dangling handoffPath falls back to my auto-handoff' $dangling 'MY-AUTO-SENTINEL' 'MY-PLAN-NOTE-SENTINEL'
  Remove-Item (Join-Path $chats 'aaaa1111.plan.json') -Force -ErrorAction SilentlyContinue

  # (h) a payload with NO chat id has no provable owner -> SILENT, never a fallback to the newest note.
  Silent 'a payload with no chat id is silent' (Invoke-Hook (Payload 'continue' ''))

  # --- MUTATIONS: the ownership checks are exactly what the assertions above depend on ---
  # (1) drop the chat filter on plans: the sibling plan (still on disk) must come back.
  WritePlan 'bbbb2222' 'SIBLING-GOAL-SENTINEL' '2030-01-01T00:00:00.000Z' (Join-Path $handoffDir '2026-12-17-sibling-new.md')
  $mut1 = Invoke-MutatedHook 'if (-not $sessionId.StartsWith($key, [StringComparison]::OrdinalIgnoreCase)) { continue }' 'if ($false) { }'
  if ($mut1) { Injects 'MUTATION 1 (no chat filter on plans) resurrects the sibling plan' $mut1 'SIBLING-GOAL-SENTINEL' }
  Remove-Item (Join-Path $chats 'bbbb2222.plan.json') -Force -ErrorAction SilentlyContinue
  # (2) drop the chat filter on notes: the newest note of the workspace (the sibling's auto-handoff)
  # must be injected in place of mine.
  $mut2 = Invoke-MutatedHook 'Where-Object { $_.Name -match $pat }' 'Where-Object { $true }'
  if ($mut2) { Injects 'MUTATION 2 (no chat filter on notes) injects the newest sibling note' $mut2 'OTHER-AUTO-SENTINEL' }

  # --- a non-matching prompt is silent ---
  Silent 'a non-matching prompt is silent' (Invoke-Hook (Payload 'add a disk metric'))

  # --- a longer sentence containing the word is silent (whole-prompt, not substring) ---
  Silent 'a longer sentence containing the word is silent' (Invoke-Hook (Payload 'please continue with the plan'))
  Silent 'a word merely starting with a resume word is silent' (Invoke-Hook (Payload 'continuex'))

  # --- malformed JSON on stdin is silent, exit 0 ---
  Silent 'malformed JSON on stdin is silent' (Invoke-Hook '{ this is not json')
  # --- empty stdin is silent, exit 0 ---
  Silent 'empty stdin is silent' (Invoke-Hook '')
  # extra: a well-formed payload with no prompt field at all is silent, never a crash
  Silent 'a payload with no prompt field is silent' (Invoke-Hook '{"hook_event_name":"UserPromptSubmit","cwd":"x"}')
}
finally {
  if ($null -eq $oldAppData) { Remove-Item Env:APPDATA -ErrorAction SilentlyContinue } else { $env:APPDATA = $oldAppData }
  if ($null -eq $oldAqHome) { Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue } else { $env:AGENTQ_HOME = $oldAqHome }
  if ($null -eq $oldStopDir) { Remove-Item Env:CODAI_STOP_STATE_DIR -ErrorAction SilentlyContinue } else { $env:CODAI_STOP_STATE_DIR = $oldStopDir }
  if ($null -eq $oldNoCost) { Remove-Item Env:AGENTQ_NO_HOOK_COST -ErrorAction SilentlyContinue } else { $env:AGENTQ_NO_HOOK_COST = $oldNoCost }
  Remove-Item $store -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item $ws -Recurse -Force -ErrorAction SilentlyContinue
}

if ($fail) { Write-Host "$fail failure(s)"; exit 1 }
Write-Host 'all user-prompt-resume cases passed'
exit 0
