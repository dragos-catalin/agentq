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
Remove-Item Env:AGENTQ_SESSION -ErrorAction SilentlyContinue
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
Check 'a missing agent host yields a self-describing token' ([bool]($t1 -match '^nostable-\d+-\d+$')) "t1=[$t1]"
Check 'the token is stable across calls in one process' ($t1 -eq $t2) "t1=[$t1] t2=[$t2]"
Check 'the token is NOT a bare pid' (-not ($t1 -match '^\d+$')) "t1=[$t1]"
Check 'the session carries the token' ($sess2 -eq "term-$t1") "session2=[$sess2] token=[$t1]"

# ---- the mutant: the old bare-parent fallback ------------------------------------------
Write-Output '== the check can fail (mutation) =='
$mut = $src.Replace('$script:AgentHostPidCache = Get-UnstableSessionToken', '$script:AgentHostPidCache = $(if ($parent) { $parent } else { $PID })')
Check 'the mutation applies (not a no-op)' ($mut -ne $src)
if ($mut -ne $src) {
    $mutHead = @()
    foreach ($r in $rv) { $m = [regex]::Match($mut, $r); if ($m.Success) { $mutHead += $m.Value } }
    foreach ($fn in 'Get-AgentHostPid', 'Get-SessionId') { $m = [regex]::Match($mut, "(?s)function $fn \{.*?\n\}"); if ($m.Success) { $mutHead += $m.Value } }
    $probe2 = Join-Path $tmp 'probe-mutant.ps1'
    $mutBody = @'
$script:AgentHostNames = @('no-such-agent-host-xyz')
Write-Output ("t1=" + (Get-AgentHostPid))
'@
    [IO.File]::WriteAllText($probe2, (($mutHead -join [string][char]10) + [string][char]10 + $mutBody), (New-Object Text.UTF8Encoding($true)))
    $out2 = & pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe2 2>$null | Out-String
    $mt = ([regex]::Match($out2, 't1=(.+)')).Groups[1].Value.Trim()
    Check 'mutant KILLED (a bare pid is what the property refuses)' (-not ($mt -match '^nostable-')) "mutant t1=[$mt]"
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

Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Output ''
if ($fail) { Write-Output "FAIL $fail"; exit 1 }
Write-Output "PASS $pass   FAIL 0"
exit 0
