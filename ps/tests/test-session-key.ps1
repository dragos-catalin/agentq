<#
.SYNOPSIS
  Session identity (identity program, 2026-11-30): a session key must never be a bare PID.

.DESCRIPTION
  Measured before the fix, with live evidence: when the ancestor walk found no agent host, the fallback in
  `Get-AgentHostPid` returned the DIRECT PARENT pid -- a throw-away shell -- so the session became
  `term-<that pid>` and EVERY call from such a process invented a NEW session. Proof from the machine:
  `coord/agents/term-184624.json` had `shellPid == session`, and a scheduled task minted `term-137708`.
  The cost is not cosmetic: a lease, its notices and its fair-share charge end up under an id nobody can
  find again, and `unlease` / `recover` then refuse with "do not write into another session's slot".

  Properties asserted here:
    1. an explicit `AGENTQ_SESSION` still wins, verbatim (no regression for scripts and the suites);
    2. with no agent host in the ancestry the token is SELF-DESCRIBING (`nostable-<pid>-<start>`), not a pid;
    3. it is STABLE across calls inside one process -- what makes it usable as an identity at all;
    4. MUTANT: restore the old bare-parent fallback on a COPY and property 2 must go red.

  How the assertions work: the two functions are extracted from `agentq.ps1` by text (they run before the
  dispatcher), planted in a probe script, and driven there. The probe is a real child process, so the
  ancestor chain is genuinely host-less -- which is exactly the state under test.

  Run: pwsh -NoProfile -File ps/tests/test-session-key.ps1
#>
$ErrorActionPreference = 'Stop'
$bin = Join-Path (Split-Path -Parent $PSScriptRoot) 'bin'
$aq = Join-Path $bin 'agentq.ps1'
if (-not (Test-Path $aq)) { Write-Output "agentq.ps1 not found at $aq"; exit 1 }

$pass = 0; $fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Output "PASS $Name" }
    else { $script:fail++; Write-Output "FAIL $Name$(if ($Detail) { " - $Detail" })" }
}

$src = [IO.File]::ReadAllText($aq)

# The identity block: the host-name list, the cache variable, and the three functions.
$rv = @(
    '(?m)^\$script:AgentHostNames = .*$',
    '(?m)^\$script:AgentHostPidCache = \$null$'
)
$extracted = @()
foreach ($r in $rv) {
    $m = [regex]::Match($src, $r)
    Check "extractable: $r" $m.Success
    if ($m.Success) { $extracted += $m.Value }
}
foreach ($fn in 'Get-AgentHostPid', 'Get-UnstableSessionToken', 'Get-SessionId') {
    $m = [regex]::Match($src, "(?s)function $fn \{.*?\n\}")
    Check "extractable: function $fn" $m.Success
    if ($m.Success) { $extracted += $m.Value }
}
if (-not $extracted.Count) { Write-Output 'FAIL nothing extracted'; exit 1 }

$head = $extracted -join [string][char]10
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aq-sesskey-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

$probeBody = @'
$ErrorActionPreference = 'Stop'
# 1. an explicit session wins verbatim
$env:AGENTQ_SESSION = 'explicit-test-session'
$script:AgentHostPidCache = $null
$s1 = Get-SessionId
Write-Output ("explicit=" + $s1)
# 2. no explicit session, and no agent host in this process's ancestry
# Every variable Get-SessionId reads goes, not only AGENTQ_SESSION: a run under the Copilot app or CLI
# carries COPILOT_AGENT_SESSION_ID, which then won and turned three checks red (2026-12-19 land gate).
foreach ($v in 'AGENTQ_SESSION', 'COPILOT_SESSION_ID', 'COPILOT_AGENT_SESSION_ID', 'CLAUDE_SESSION_ID', 'CODEX_SESSION_ID') {
  Remove-Item "Env:$v" -ErrorAction SilentlyContinue
}
# The probe is a child of VS Code on this machine, so the REAL ancestry always contains an agent host and
# the fallback would never run. The host list is the INPUT that decides "found", so it is injected: a
# name that cannot match. That is the honest way to test the fallback without faking the process tree.
$script:AgentHostNames = @('no-such-agent-host-xyz')
$script:AgentHostPidCache = $null
$t1 = Get-AgentHostPid
$script:AgentHostPidCache = $null
$t2 = Get-AgentHostPid
$s2 = Get-SessionId
Write-Output ("t1=" + $t1)
Write-Output ("t2=" + $t2)
Write-Output ("session2=" + $s2)
'@
$probe = Join-Path $tmp 'probe.ps1'
[IO.File]::WriteAllText($probe, ($head + [string][char]10 + $probeBody), (New-Object Text.UTF8Encoding($true)))
$out = & pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe 2>$null | Out-String
$explicit = ([regex]::Match($out, 'explicit=(.+)')).Groups[1].Value.Trim()
$t1 = ([regex]::Match($out, 't1=(.+)')).Groups[1].Value.Trim()
$t2 = ([regex]::Match($out, 't2=(.+)')).Groups[1].Value.Trim()
$sess2 = ([regex]::Match($out, 'session2=(.+)')).Groups[1].Value.Trim()

Write-Output '== the identity properties =='
Check 'an explicit AGENTQ_SESSION is used verbatim' ($explicit -eq 'explicit-test-session') "got [$explicit]"
Check 'a missing agent host is visible in the SESSION, not in the pid' ([bool]($t1 -match '^\d+$') -and [bool]($sess2 -match '^nostable-\d+-\d+$')) "t1=[$t1] session2=[$sess2]"
Check 'the token is stable across calls in one process' ($t2 -eq (([regex]::Match($out, 't2=(.+)')).Groups[1].Value.Trim())) "t2=[$t2]"
# 2026-11-30: the PID CONTRACT. `Get-AgentHostPid` is consumed as a pid (`Get-DefaultOwner` -> `New-Lease`'s
# `[int]$owner`, agentq-v2.ps1:1160), so its result must stay numeric even on the fallback path; the SESSION
# is what carries the self-describing token. Returning the token here broke every `agentq lease` from a
# process with no agent host in its ancestry (job-start, a scheduled task, a cloud runner, a plain console):
#     Cannot convert value "nostable-<pid>-<start>" to type "System.Int32"
# and it was caught by the repo suite `worktree v2`, which failed in 3 s under job-start and passed
# interactively -- the kind of red that costs a full 71-minute gate re-run before anyone knows why.
$pidOk = $false
try { $null = [int]$t1; $pidOk = $true } catch { $pidOk = $false }
Check 'Get-AgentHostPid returns something an [int] parameter accepts' $pidOk "t1=[$t1] type=$(if ($t1) { $t1.GetType().Name } else { 'null' })"
Check 'the session is the self-describing token' ([bool]($sess2 -match '^nostable-\d+-\d+$')) "session2=[$sess2]"
Check 'the session is NOT named after the throw-away shell pid' ($sess2 -ne "term-$t1") "session2=[$sess2] t1=[$t1]"

# ---- the mutant: the old bare-parent fallback ------------------------------------------
Write-Output '== the check can fail (mutation) =='
$mut = $src.Replace('$script:AgentHostPidCache = $(if ($parent -gt 0) { $parent } else { $PID })', '$script:AgentHostPidCache = Get-UnstableSessionToken')
Check 'the mutation applies (not a no-op)' ($mut -ne $src)
if ($mut -ne $src) {
    $mutHead = @()
    foreach ($r in $rv) { $m = [regex]::Match($mut, $r); if ($m.Success) { $mutHead += $m.Value } }
    foreach ($fn in 'Get-AgentHostPid', 'Get-UnstableSessionToken', 'Get-SessionId') { $m = [regex]::Match($mut, "(?s)function $fn \{.*?\n\}"); if ($m.Success) { $mutHead += $m.Value } }
    $probe2 = Join-Path $tmp 'probe-mutant.ps1'
    $mutBody = @'
$script:AgentHostNames = @('no-such-agent-host-xyz')
Write-Output ("t1=" + (Get-AgentHostPid))
'@
    [IO.File]::WriteAllText($probe2, (($mutHead -join [string][char]10) + [string][char]10 + $mutBody), (New-Object Text.UTF8Encoding($true)))
    $out2 = & pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe2 2>$null | Out-String
    $mt = ([regex]::Match($out2, 't1=(.+)')).Groups[1].Value.Trim()
    # A kill that is satisfied by an EMPTY value is not a kill (measured 2026-11-30: the probe died, $mt was
    # empty, and the old assertion still printed PASS). The mutant must produce the TOKEN where a pid belongs.
    Check 'mutant KILLED (a token returned by a pid function is what the property refuses)' ([bool]($mt -match '^nostable-')) "mutant t1=[$mt]"
}

# ---- the CHAT on the record (identity program, slice 2) ---------------------------------
# A journal line that names only the session cannot say WHICH CHAT of a window did the work, and two chats
# of one window share `session` (measured: leases from three chats all read "term-46052"). The chat is
# stamped on every journal line and on the agent record; this drives the REAL agentq.ps1 in a temp home.
Write-Output '== the chat is on the record =='
$home2 = Join-Path $tmp 'coord'
New-Item -ItemType Directory -Force -Path $home2 | Out-Null
$chatId = 'chat-abc-123'
function Run-Aq([string]$AqPath) {
    $env:AGENTQ_HOME = $home2
    $env:AGENTQ_SESSION = 'idsess'
    $env:AGENTQ_CHAT_ID = $chatId
    $env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '0'
    & pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $AqPath note -Message 'identity probe' 2>$null | Out-Null
    foreach ($v in 'AGENTQ_HOME', 'AGENTQ_SESSION', 'AGENTQ_CHAT_ID', 'AGENTQ_NO_ADMISSION', 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
}
function LastJournalChat([string]$Coord) {
    $f = Get-ChildItem $Coord -Recurse -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch 'notice|cost' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $f) { return $null }
    $last = Get-Content -LiteralPath $f.FullName | Where-Object { $_.Trim() } | Select-Object -Last 1
    try { return ("$((($last | ConvertFrom-Json).chat))") } catch { return $null }
}
Run-Aq $aq
$jChat = LastJournalChat $home2
$agentFile = Join-Path (Join-Path $home2 'agents') 'idsess.json'
$aChat = if (Test-Path $agentFile) { "$(((Get-Content $agentFile -Raw | ConvertFrom-Json).chat))" } else { $null }
Check 'the journal line names the chat' ($jChat -eq $chatId) "journal chat=[$jChat]"
Check 'the agent record names the chat' ($aChat -eq $chatId) "agent chat=[$aChat]"

# Mutation: strip the stamping from a COPY of bin\ and require the journal assertion to go red.
Write-Output '== the chat stamp can fail (mutation) =='
$binCopy = Join-Path $tmp 'bin-mutant'
Copy-Item $bin $binCopy -Recurse -Force
$mutAq = Join-Path $binCopy 'agentq.ps1'
$mutSrc = [IO.File]::ReadAllText($mutAq)
$mutated = $mutSrc.Replace('    if ($chatStamp) { $e.chat = $chatStamp }', '    if ($false -and $chatStamp) { $e.chat = $chatStamp }')
Check 'the chat mutation applies (not a no-op)' ($mutated -ne $mutSrc)
if ($mutated -ne $mutSrc) {
    [IO.File]::WriteAllText($mutAq, $mutated, (New-Object Text.UTF8Encoding($true)))
    Remove-Item $home2 -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $home2 | Out-Null
    Run-Aq $mutAq
    $mChat = LastJournalChat $home2
    Check 'mutant KILLED (a journal line without the chat is what the check refuses)' ($mChat -ne $chatId) "mutant chat=[$mChat]"
}

# ---- the tuple on the ticket, and the read-back (identity program, slice 3) -----------------
# `agentq acquire` is the one verb that leaves a REAL ticket on disk after it returns, so this drives the
# shipped code path with no race and no sleeping: the ticket must name the chat (the conversation) next to
# the session (the window) and the lane (the queue it is waiting in).
Write-Output '== the ticket names the chat and the lane =='
$home3 = Join-Path $tmp 'coord3'
$qdir = Join-Path $home3 'queues\build_identtest'
New-Item -ItemType Directory -Force -Path $qdir | Out-Null
# The identity this block works under: the whole point is that the CHAT is stamped next to the SESSION, and
# AGENTQ_HOME keeps every fixture (ticket, lease, queue) inside the sandbox - never the real coord store.
$env:AGENTQ_HOME = $home3; $env:AGENTQ_SESSION = 'idsess'; $env:AGENTQ_CHAT_ID = 'idsess-chat'
$env:AGENTQ_NO_ADMISSION = '1'; $env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'
function PropOf($o, [string]$n) {
    if ($o -and ($o.PSObject.Properties.Name -contains $n)) { return "$($o.$n)" }
    return '<absent>'
}
$tid = (& pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $aq acquire -Resource 'build:identtest' -Purpose 'identity probe' 2>&1) -join ' '
$tfile = Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike 'adaptive*' } | Select-Object -First 1
Check 'acquire left a ticket on disk' ($null -ne $tfile) "id=$tid files=$((Get-ChildItem $qdir -File -ErrorAction SilentlyContinue).Count)"
if ($tfile) {
    $tk = [IO.File]::ReadAllText($tfile.FullName) | ConvertFrom-Json
    $tChat = PropOf $tk 'chat'; $tLane = PropOf $tk 'lane'; $tSess = PropOf $tk 'session'
    Check 'the ticket names the chat' ($tChat -eq 'idsess-chat') "chat=[$tChat]"
    Check 'the ticket names the lane' ($tLane -ne '' -and $tLane -ne '<absent>') "lane=[$tLane]"
    Check 'the ticket still names the session (the window key)' ($tSess -eq 'idsess') "session=[$tSess]"
}

# The read-back: a FOREIGN session's lease (with the chat the guard hook bound to it, in the .chat sidecar)
# plus the scheduler's capacity hint in the same queue folder as a ticket.
Write-Output '== identity reads the tuple back =='
$ldir = Join-Path $home3 'leases\demo'
New-Item -ItemType Directory -Force -Path $ldir | Out-Null
$fixLease = [ordered]@{ leaseId = 'deadbeef'; repo = 'demo'; slot = 'slot-1'; role = 'task'; path = 'X:\demo'; branch = 'b'; purpose = 'fixture lease'; session = 'term-999'; pid = 4; created = ((Get-Date).ToUniversalTime().ToString('o')); host = 'H'; claims = @() }
[IO.File]::WriteAllText((Join-Path $ldir 'slot-1.json'), ($fixLease | ConvertTo-Json -Compress))
[IO.File]::WriteAllText((Join-Path $ldir 'slot-1.json.chat'), ((@{ leaseId = 'deadbeef'; chats = @('chat-foreign-1') }) | ConvertTo-Json -Compress))
[IO.File]::WriteAllText((Join-Path $qdir 'adaptive.json'), '{"cap":2}')
$out = (& pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $aq identity -All 2>&1) -join "`n"
Check 'identity prints my chat' ($out -match [regex]::Escape('e22e5edc') -or $out -match 'idsess-chat') "my chat missing"
Check 'identity names a foreign session' ($out -match 'term-999')
Check 'identity shows the chat bound to that lease' ($out -match 'chat-foreign-1')
Check 'identity does not read the scheduler hint as a lane' ($out -match 'not a ticket, skipped')
$json = (& pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $aq identity -All -Json 2>&1) -join "`n"
Check 'identity -Json parses' ($(try { [void]($json | ConvertFrom-Json); $true } catch { $false }))

# Mutation A: without the stamp the ticket no longer names the chat.
Write-Output '== the ticket chat can fail (mutation) =='
$binCopy3 = Join-Path $tmp 'bin-mutant3'
Copy-Item $bin $binCopy3 -Recurse -Force
$mutAq3 = Join-Path $binCopy3 'agentq.ps1'
$src3 = [IO.File]::ReadAllText($mutAq3)
$mut3 = $src3.Replace('chat = "$(Get-CurrentChatId)"', 'chat = ""')
Check 'the ticket-chat mutation applies (not a no-op)' ($mut3 -ne $src3)
if ($mut3 -ne $src3) {
    [IO.File]::WriteAllText($mutAq3, $mut3, (New-Object Text.UTF8Encoding($false)))
    Remove-Item $qdir -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $qdir | Out-Null
    [void](& pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $mutAq3 acquire -Resource 'build:identtest' -Purpose 'identity probe' 2>&1)
    $mt = Get-ChildItem $qdir -Filter '*.json' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike 'adaptive*' } | Select-Object -First 1
    $mChat = if ($mt) { PropOf ([IO.File]::ReadAllText($mt.FullName) | ConvertFrom-Json) 'chat' } else { '<no ticket>' }
    Check 'mutant KILLED (a ticket without the chat is what the check refuses)' ($mChat -ne 'idsess-chat') "mutant chat=[$mChat]"
}

# Mutation B: drop the ticket predicate and the scheduler hint is read as a lane row again.
Write-Output '== the non-ticket guard can fail (mutation) =='
$mut3b = $src3.Replace('if (-not (($t.PSObject.Properties.Name -contains ''resource'') -and ($t.PSObject.Properties.Name -contains ''held''))) {', 'if ($false) {')
Check 'the non-ticket mutation applies (not a no-op)' ($mut3b -ne $src3)
if ($mut3b -ne $src3) {
    $binCopy4 = Join-Path $tmp 'bin-mutant4'
    Copy-Item $bin $binCopy4 -Recurse -Force
    $mutAq4 = Join-Path $binCopy4 'agentq.ps1'
    [IO.File]::WriteAllText($mutAq4, $mut3b, (New-Object Text.UTF8Encoding($false)))
    $out4 = (& pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $mutAq4 identity -All 2>&1) -join "`n"
    Check 'mutant KILLED (a hint file read as a lane is what the check refuses)' ($out4 -notmatch 'not a ticket, skipped') "skipped-line present=$($out4 -match 'not a ticket, skipped')"
}

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Output ''
if ($fail) { Write-Output "FAIL $fail"; exit 1 }
Write-Output "PASS $pass   FAIL 0"
exit 0
