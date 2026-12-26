# guard-tooluse.ps1 ADR 0001 rules: leased-slot delete blocks, raw worktree add/remove blocks, lease
# renewal on touch. Then MUTATION tests: each rule is disabled in a copy of the guard and the
# matching block case must start to PASS through (proves the test actually exercises that rule).
param(
  [string]$Guard = (Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1'),
  [string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1')
)
$ErrorActionPreference = 'Stop'
$Guard = (Resolve-Path $Guard).Path
$fx = Join-Path $env:TEMP ('gv2-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:CODAI_WT_ROOT = "$fx\.wt"; $env:AGENTQ_HOME = "$fx\coord"
New-Item -ItemType Directory -Force "$fx\coord\leases\brivio", "$fx\.wt\brivio\task-2", "$fx\.wt\brivio\task-3" | Out-Null
$slot = "$fx\.wt\brivio\task-2"
@{ leaseId = 'L1'; repo = 'brivio'; slot = 'task-2'; path = $slot; session = 'other-agent'; purpose = 'live work' } | ConvertTo-Json | Set-Content "$fx\coord\leases\brivio\task-2.json"
Set-Content "$fx\coord\leases\brivio\task-2.json.hb" ''
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d" -ForegroundColor Red; $script:fails++ } }
# Returns $true when the guard BLOCKS (VS Code dialect: JSON deny on stdout, exit 0).
# Since axiom D-40 (2026-10-19) a soft rule is a WARNING (allowed, additionalContext): `flag = $true`
# cases expect that warning instead of a deny, and Flags() is what the mutations check for them.
function Hook([string]$g, [string]$command, [string]$tool = 'run_in_terminal') {
  $p = @{ hook_event_name = 'PreToolUse'; tool_name = $tool; tool_input = @{ command = $command } } | ConvertTo-Json -Compress
  ($p | pwsh -NoProfile -File $g 2>$null) -join ''
}
function Blocks([string]$g, [string]$command, [string]$tool = 'run_in_terminal') { (Hook $g $command $tool) -match '"permissionDecision":"deny"' }
function Flags([string]$g, [string]$command) { $o = Hook $g $command; ($o -match 'WARNING \(allowed\)') -and ($o -notmatch '"permissionDecision":"deny"') }
$cases = [ordered]@{
  'rm leased slot'                  = @{ cmd = "Remove-Item -Recurse -Force '$slot'"; block = $true; rule = 'lease-delete' }
  'rmdir /s leased slot'            = @{ cmd = "cmd /c rmdir /s /q `"$slot`""; block = $true; rule = 'lease-delete' }
  'rm -rf parent of leased slot'    = @{ cmd = "Remove-Item -Recurse -Force '$fx\.wt\brivio'"; block = $true; rule = 'lease-delete' }
  'delete file inside slot allowed' = @{ cmd = "Remove-Item '$slot\src\a.ts'"; block = $false; rule = '' }
  'rm leased slot trailing slash'   = @{ cmd = "Remove-Item -Recurse '$slot\'"; block = $true; rule = 'lease-delete' }
  'rm unleased slot allowed'        = @{ cmd = "Remove-Item -Recurse -Force '$fx\.wt\brivio\task-3'"; block = $false; rule = '' }
  'worktree.ps1 prune allowed'      = @{ cmd = "pwsh -NoProfile -File C:\x\worktree.ps1 prune -All"; block = $false; rule = '' }
  'raw worktree add (even in .wt)'  = @{ cmd = "git -C E:\gh\brivio worktree add $fx\.wt\brivio\x HEAD"; block = $false; flag = $true; rule = 'raw-add' }
  'raw worktree remove'             = @{ cmd = "git -C E:\gh\brivio worktree remove $fx\.wt\brivio\task-3"; block = $false; flag = $true; rule = 'raw-remove' }
  'raw worktree move'               = @{ cmd = "git worktree move a b"; block = $false; flag = $true; rule = 'raw-remove' }
  'raw worktree remove --force'     = @{ cmd = "git worktree remove --force $fx\.wt\brivio\task-3"; block = $true; rule = 'force-hard' }
  'agentq lease allowed'            = @{ cmd = "pwsh -NoProfile -File C:\x\agentq.ps1 lease -Purpose x"; block = $false; rule = '' }
  'read inside leased slot allowed' = @{ cmd = "Get-Content '$slot\a.txt'"; block = $false; rule = '' }
  'rmdir other dir; list wt root'   = @{ cmd = "cmd /c rmdir /s /q `"$fx\.wt\brivio\task-3`"; Get-ChildItem $fx\.wt -Directory"; block = $false; rule = '' }
  'list; then rm -r leased slot'    = @{ cmd = "Get-ChildItem $fx\.wt; Remove-Item -Recurse '$slot'"; block = $true; rule = 'lease-delete' }
  'delete codai1 serving node blocked' = @{ cmd = "gcloud compute instances delete codai1-pd-prefill-47eaf09b --zone us-west3-c --project codai-inference --quiet"; block = $true; rule = 'node-delete' }
  'delete by --filter blocked'         = @{ cmd = "gcloud compute instances delete --filter=`"name~k3probe`" --project codai-inference --quiet"; block = $true; rule = 'node-delete' }
  'delete serving unified blocked'     = @{ cmd = "gcloud compute instances delete codai1-auto-b200-d813eefe --zone us-west3-c --project codai-inference --quiet"; block = $true; rule = 'node-delete' }
  'delete stock probe allowed'         = @{ cmd = "gcloud compute instances delete codai1-stock-probe-1a2b3c4d --zone us-west3-c --project codai-inference --quiet"; block = $false; rule = '' }
  'delete bake instance allowed'       = @{ cmd = "gcloud compute instances delete codai1-bake-win-desktop-1 --zone europe-west1-b --project codai-inference --quiet"; block = $false; rule = '' }
  'list instances allowed'             = @{ cmd = 'gcloud compute instances list --project codai-inference'; block = $false; rule = '' }
  'delete unrelated vm allowed'        = @{ cmd = 'gcloud compute instances delete some-other-vm --zone us-central1-a'; block = $false; rule = '' }
  # Start-Process of a console host: hidden or refused (2026-12-16; A/B measured, live catch 15:06).
  'startproc plain pwsh blocked'       = @{ cmd = 'Start-Process pwsh -NoProfile -Command "x"'; block = $true; rule = 'startproc-hide' }
  'startproc redirects blocked'        = @{ cmd = 'Start-Process pwsh -ArgumentList @("-NoProfile") -RedirectStandardOutput o.txt -RedirectStandardError e.txt -PassThru'; block = $true; rule = 'startproc-hide' }
  'startproc cmd /c blocked'           = @{ cmd = 'Start-Process cmd -ArgumentList @("/c","echo hi")'; block = $true; rule = 'startproc-hide' }
  'startproc -FilePath quoted blocked' = @{ cmd = 'Start-Process -FilePath "C:\Program Files\PowerShell\7\pwsh.exe" -ArgumentList "-NoProfile"'; block = $true; rule = 'startproc-hide' }
  'startproc with -WindowStyle Hidden allowed' = @{ cmd = 'Start-Process pwsh -WindowStyle Hidden -ArgumentList @("-NoProfile","-Command","x")'; block = $false; rule = '' }
  'startproc with -NoNewWindow allowed' = @{ cmd = 'Start-Process pwsh -NoNewWindow -ArgumentList @("-NoProfile")'; block = $false; rule = '' }
  'startproc gui app allowed'          = @{ cmd = 'Start-Process notepad'; block = $false; rule = '' }
  'startproc variable target allowed'  = @{ cmd = 'Start-Process $exe -ArgumentList x'; block = $false; rule = '' }
  'startproc argument mention allowed' = @{ cmd = 'Start-Process notepad -ArgumentList "pwsh"'; block = $false; rule = '' }
  # extended 2026-12-16: the `start` alias, cmd's builtin start, and python spawns
  'start alias blocked'                = @{ cmd = 'start pwsh -ArgumentList @("-NoProfile")'; block = $true; rule = 'startproc-hide' }
  'start gui allowed'                  = @{ cmd = 'start notepad'; block = $false; rule = '' }
  'cmd /c start blocked'               = @{ cmd = 'cmd /c start pwsh -NoProfile'; block = $true; rule = 'cmdstart-hide' }
  'cmd /c start /b allowed'            = @{ cmd = 'cmd /c start /b pwsh -NoProfile'; block = $false; rule = '' }
  'pythonw blocked'                    = @{ cmd = 'pythonw scripts/tray.py'; block = $true; rule = 'pyw-hide' }
  'python inline subprocess warns'     = @{ cmd = 'python -c "import subprocess; subprocess.run([''pwsh''])"'; flag = $true; rule = '' }
  'python inline with CREATE_NO_WINDOW allowed' = @{ cmd = 'python -c "import subprocess; subprocess.run([''pwsh''], creationflags=0x08000000)"'; block = $false; rule = '' }
  # scheduled tasks that run a console host directly (caught live 20:13: a sibling chat's one-shot retry task)
  'schtasks create pwsh direct blocked'= @{ cmd = 'schtasks /Create /TN rs-retry /SC ONCE /ST 21:00 /F /TR "pwsh -NoProfile -File E:\gh\.copilot-tmp\rs-land4.ps1"'; block = $true; rule = 'schtask-hide' }
  'schtasks create cmd direct blocked' = @{ cmd = 'schtasks /Create /TN x /SC DAILY /TR "cmd /c echo hi"'; block = $true; rule = 'schtask-hide' }
  'schtasks create via hidden-run allowed' = @{ cmd = 'schtasks /Create /TN x /SC ONCE /TR "wscript.exe C:\Users\vladu\.copilot\bin\hidden-run.vbs --wait pwsh -File a.ps1"'; block = $false; rule = '' }
  'schtasks query allowed'             = @{ cmd = 'schtasks /query /tn x /v /fo list'; block = $false; rule = '' }
  'new-scheduledtaskaction pwsh blocked' = @{ cmd = 'New-ScheduledTaskAction -Execute ''pwsh.exe'' -Argument ''-NoProfile -File a.ps1'''; block = $true; rule = 'taskaction-hide' }
  'new-scheduledtaskaction wscript allowed' = @{ cmd = 'New-ScheduledTaskAction -Execute ''wscript.exe'' -Argument ''C:\Users\vladu\.copilot\bin\hidden-run.vbs --wait pwsh -File a.ps1'''; block = $false; rule = '' }
  # round 4 (2026-12-16): CIM/WMI process creation, a Start-Process nested in another shell's
  # -Command, and its -EncodedCommand twin - the remaining side doors to the same visible flash.
  'cim create pwsh blocked'            = @{ cmd = "Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine='pwsh -NoProfile -Command exit'}"; block = $true; rule = 'cim-hide' }
  'cim read allowed'                   = @{ cmd = 'Get-CimInstance Win32_Process | Select-Object -First 1 ProcessId'; block = $false; rule = '' }
  'cim hidden-run allowed'             = @{ cmd = "Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine='wscript.exe C:\Users\vladu\.copilot\bin\hidden-run.vbs --wait pwsh -NoProfile -File x.ps1'}"; block = $false; rule = '' }
  'cim variable commandline allowed'   = @{ cmd = 'Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{CommandLine=$cl}'; block = $false; rule = '' }
  'wmic call create cmd blocked'       = @{ cmd = 'wmic process call create "cmd /c exit"'; block = $true; rule = 'wmic-hide' }
  'wmic query allowed'                 = @{ cmd = 'wmic process list brief'; block = $false; rule = '' }
  'nested -Command start-process blocked' = @{ cmd = 'pwsh -NoProfile -Command "Start-Process pwsh -ArgumentList ''-Command'',''exit''"'; block = $true; rule = 'nested-hide' }
  'nested -Command hidden allowed'     = @{ cmd = 'pwsh -NoProfile -Command "Start-Process pwsh x -WindowStyle Hidden"'; block = $false; rule = '' }
  'nested -Command read allowed'       = @{ cmd = 'pwsh -NoProfile -Command "Get-Process pwsh"'; block = $false; rule = '' }
  'encoded command spawn blocked'      = @{ cmd = ('pwsh -NoProfile -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Process pwsh -Command exit'))); block = $true; rule = 'nested-hide' }
  'encoded command hidden allowed'     = @{ cmd = ('pwsh -NoProfile -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Process pwsh x -WindowStyle Hidden'))); block = $false; rule = '' }
  'encoded command bad base64 allowed' = @{ cmd = 'pwsh -NoProfile -EncodedCommand not-base64-at-all'; block = $false; rule = '' }
}
foreach ($k in $cases.Keys) {
  $c = $cases[$k]
  if ($c.flag) { Check "guard: $k (warning, allowed)" (Flags $Guard $c.cmd) $c.cmd }
  else { Check "guard: $k" ((Blocks $Guard $c.cmd) -eq $c.block) $c.cmd }
}

# renewal: touching the slot refreshes its heartbeat
[IO.File]::SetLastWriteTimeUtc("$fx\coord\leases\brivio\task-2.json.hb", [DateTime]::UtcNow.AddHours(-5))
$null = Blocks $Guard "Get-Content '$slot\a.txt'"
$age = ([DateTime]::UtcNow - (Get-Item "$fx\coord\leases\brivio\task-2.json.hb").LastWriteTimeUtc).TotalMinutes
Check 'guard renews lease heartbeat when a tool call touches the slot' ($age -lt 1) "age ${age} min"
$p = @{ hook_event_name = 'PreToolUse'; tool_name = 'read_file'; tool_input = @{ filePath = "$slot\a.txt" } } | ConvertTo-Json -Compress
[IO.File]::SetLastWriteTimeUtc("$fx\coord\leases\brivio\task-2.json.hb", [DateTime]::UtcNow.AddHours(-5))
$null = $p | pwsh -NoProfile -File $Guard 2>$null
$age = ([DateTime]::UtcNow - (Get-Item "$fx\coord\leases\brivio\task-2.json.hb").LastWriteTimeUtc).TotalMinutes
Check 'guard renews lease on a file-path tool (read_file)' ($age -lt 1) "age ${age} min"

# ---- ADR 0020 D2: a slot's destructive git ops belong to its CURRENT lease holder (2026-12-25) ------------
# 2026-12-25 01:34Z fda77477, whose codai/task-2 lease had been re-leased to WS4 (term-70088), ran
# `git reset --hard origin/main` there and moved WS4's fresh branch; 2026-12-24 WS2 reset + committed in task-8
# after WS9 leased it (7 files lost) and WS5 ran a checkout in WS3's task-5. The verdict comes from the lease
# files and the CALLER's identity in the payload (session_id / sessionId), never from a process.
$appA = 'aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa'   # an app session (stable id) holding task-4
$appB = 'bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb'   # another app session: holds land; task-6 is quarantined for it
$chatV = 'cccccccc-3333-4333-8333-cccccccccccc'  # a VS Code chat: rented task-5 for window term-4242, and was
                                                 # adopted into task-4's record by the pre-P1 hint (live shape)
$chatW = 'dddddddd-4444-4444-8444-dddddddddddd'  # a sibling VS Code chat, bound to task-5 by an earlier call
$chatZ = 'eeeeeeee-5555-4555-8555-eeeeeeeeeeee'  # a VS Code chat with no tie to task-5
$fda = 'f0a77477-0000-4000-8000-000000000000'    # the incident's ex-holder (an app session)
$ws4chat = 'f4f4f4f4-6666-4666-8666-f4f4f4f4f4f4' # WS4's chat, which re-leased the slot for window term-70088
$lr = "$fx\coord\leases\brivio"
$s3 = "$fx\.wt\brivio\task-3"; $s4 = "$fx\.wt\brivio\task-4"; $s5 = "$fx\.wt\brivio\task-5"; $s6 = "$fx\.wt\brivio\task-6"
$s7 = "$fx\.wt\brivio\task-7"; $sLand = "$fx\.wt\brivio\land"
New-Item -ItemType Directory -Force $s4, $s5, $s6, $s7, $sLand | Out-Null
@{ leaseId = 'L4'; repo = 'brivio'; slot = 'task-4'; path = $s4; session = $appA; chat = $chatV; purpose = 'app work' } | ConvertTo-Json | Set-Content "$lr\task-4.json"
@{ leaseId = 'L5'; repo = 'brivio'; slot = 'task-5'; path = $s5; session = 'term-4242'; chat = $chatV; purpose = 'vscode work' } | ConvertTo-Json | Set-Content "$lr\task-5.json"
@{ leaseId = 'L5'; chats = @($chatW) } | ConvertTo-Json -Compress | Set-Content "$lr\task-5.json.chat"
@{ repo = 'brivio'; slot = 'task-6'; path = $s6; holderSession = $appB; cause = 'uncommitted work of a broken lease' } | ConvertTo-Json | Set-Content "$lr\task-6.quarantine"
@{ leaseId = 'L7'; repo = 'brivio'; slot = 'task-7'; path = $s7; session = 'term-70088'; chat = $ws4chat; purpose = 'ws4/kdwn-tpu-worker-startup' } | ConvertTo-Json | Set-Content "$lr\task-7.json"
@{ leaseId = 'LL'; repo = 'brivio'; slot = 'land'; path = $sLand; session = $appB; purpose = 'land' } | ConvertTo-Json | Set-Content "$lr\land.json"
# VS Code dialect (hook_event_name; JSON deny) unless -Cli: the Copilot CLI/app dialect (sessionId; exit 2 denies).
function HookAs([string]$g, [string]$command, [string]$sid, [string]$cwd, [switch]$Cli) {
  $o = @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $command } }
  if (-not $Cli) { $o.hook_event_name = 'PreToolUse' }
  if ($sid) { if ($Cli) { $o.sessionId = $sid } else { $o.session_id = $sid } }
  if ($cwd) { $o.cwd = $cwd }
  $out = ((($o | ConvertTo-Json -Compress -Depth 5) | pwsh -NoProfile -File $g 2>&1) -join "`n")
  $code = $LASTEXITCODE
  [pscustomobject]@{ code = $code; out = $out; deny = (($out -match '"permissionDecision":"deny"') -or $code -eq 2); warn = ($out -match 'WARNING \(allowed\)') }
}
# rule 'slot-holder': ONLY the D2 block refuses it (the mutation below proves each one is D2's).
$d2 = @(
  @{ n = 'foreign app session: git -C <slot> reset --hard'; c = "git -C `"$s4`" reset --hard origin/main"; sid = $appB; expect = 'deny'; match = 'belongs to its lease holder' }
  @{ n = 'the refusal names the holder and its lease'; c = "git -C `"$s4`" reset --hard origin/main"; sid = $appB; expect = 'deny'; match = "(?s)$appA.*L4" }
  @{ n = 'holder: git -C <own slot> reset --hard (option B)'; c = "git -C `"$s4`" reset --hard origin/main"; sid = $appA; expect = 'allow' }
  @{ n = 'holder: cd <own slot>; git reset --hard (option B)'; c = "cd `"$s4`"; git reset --hard origin/main"; sid = $appA; expect = 'allow' }
  @{ n = 'holder: clean -fdx in its own slot'; c = "git -C `"$s4`" clean -fdx"; sid = $appA; expect = 'allow' }
  @{ n = 'foreign: cd <slot>; git reset --hard'; c = "cd `"$s4`"; git reset --hard HEAD~1"; sid = $appB; expect = 'deny' }
  @{ n = 'foreign: checkout <branch> (WS5, 2026-12-24)'; c = "git -C `"$s4`" checkout main"; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'foreign: switch -c'; c = "git -C `"$s4`" switch -c x"; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'foreign: restore .'; c = "git -C `"$s4`" restore ."; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'foreign: -c k=v -C "<slot>" clean -fdx'; c = "git -c core.quotepath=off -C `"$s4`" clean -fdx"; sid = $appB; expect = 'deny' }
  @{ n = 'foreign: --git-dir= --work-tree= reset --hard'; c = "git --git-dir=`"$s4\.git`" --work-tree=`"$s4`" reset --hard"; sid = $appB; expect = 'deny' }
  @{ n = 'foreign: stash (push) in the slot'; c = "git -C `"$s4`" stash"; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'foreign: branch -f'; c = "git -C `"$s4`" branch -f topic origin/main"; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'foreign: branch -D'; c = "git -C `"$s4`" branch -D topic"; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'foreign: a slot path assigned earlier in the same command'; c = "`$w = '$s4'; git -C `$w checkout main"; sid = $appB; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'a slot path the guard cannot resolve is refused'; c = "foreach (`$s in @('$s4')) { git -C `$s checkout main }"; sid = $appA; expect = 'deny'; rule = 'slot-holder'; match = 'cannot tell' }
  @{ n = 'P1: a VS Code chat adopted into an app lease is not its holder'; c = "git -C `"$s4`" checkout main"; sid = $chatV; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'window lease: the chat that rented it is the holder'; c = "git -C `"$s5`" reset --hard origin/main"; sid = $chatV; expect = 'allow' }
  @{ n = 'window lease: a chat bound to it before this call is the holder'; c = "git -C `"$s5`" checkout main"; sid = $chatW; expect = 'allow' }
  @{ n = 'window lease: a CLI caller never counts as a bound chat'; c = "git -C `"$s5`" checkout main"; sid = $chatW; cli = $true; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'window lease: another chat is refused'; c = "git -C `"$s5`" checkout main"; sid = $chatZ; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'VS Code cwd cannot vouch for the holder (persistent terminal): the generic rule stays'; c = 'git reset --hard'; sid = $chatV; cwd = $s5; expect = 'deny' }
  @{ n = 'CLI cwd: the holder resets its own slot'; c = 'git reset --hard origin/main'; sid = $appA; cwd = $s4; cli = $true; expect = 'allow' }
  @{ n = 'CLI cwd: a foreign session switches branch in it'; c = 'git checkout main'; sid = $appB; cwd = $s4; cli = $true; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'unleased slot: refused even to a live session'; c = "git -C `"$s3`" checkout main"; sid = $appA; expect = 'deny'; rule = 'slot-holder'; match = 'not leased by anyone' }
  @{ n = 'quarantined slot: refused, with the hand-back'; c = "git -C `"$s6`" checkout main"; sid = $appB; expect = 'deny'; rule = 'slot-holder'; match = 'QUARANTINED' }
  @{ n = 'no session id: the holder cannot be verified'; c = "git -C `"$s4`" checkout main"; sid = ''; expect = 'deny'; rule = 'slot-holder' }
  @{ n = 'machinery slot (land): the generic rule stands for everyone'; c = "git -C `"$sLand`" reset --hard"; sid = $appB; expect = 'deny' }
  @{ n = 'own slot + a path outside slots: the outside reset is still refused'; c = "git -C `"$s4`" reset --hard; git -C `"$fx\repo`" reset --hard"; sid = $appA; expect = 'deny' }
  @{ n = 'holder: bare stash pop keeps the shared stash@{0} warning'; c = "git -C `"$s4`" stash pop"; sid = $appA; expect = 'warn' }
  @{ n = 'incident replay: fda77477 resets the slot re-leased to WS4'; c = "git -C `"$s7`" reset --hard origin/main"; sid = $fda; expect = 'deny'; match = 'term-70088' }
  @{ n = 'incident replay: WS4 (its renting chat) may reset its own slot'; c = "git -C `"$s7`" reset --hard origin/main"; sid = $ws4chat; expect = 'allow' }
)
foreach ($c in $d2) {
  $r = HookAs $Guard $c.c $c.sid $c.cwd -Cli:([bool]$c.cli)
  $ok = switch ($c.expect) { 'deny' { $r.deny } 'allow' { -not $r.deny -and -not $r.warn } 'warn' { -not $r.deny -and $r.warn } }
  if ($ok -and $c.match) { $ok = $r.out -match $c.match }
  Check "D2: $($c.n)" $ok "$($c.c) | sid=$($c.sid) cli=$([bool]$c.cli) -> code=$($r.code) $(($r.out -replace '\s+', ' ').Substring(0, [Math]::Min(300, ($r.out -replace '\s+', ' ').Length)))"
}
foreach ($ro in @('status', 'log --oneline -3', 'diff --stat', 'stash list', 'fetch origin', 'branch --show-current', 'checkout --help', 'clean -n', 'show HEAD')) {
  $r = HookAs $Guard "git -C `"$s4`" $ro" $appB
  Check "D2: read-only 'git $ro' in a foreign slot is allowed" (-not $r.deny) $r.out
}
# The refusal is journalled (who, which slot, whose lease); the holder's own reset is journalled too, as the
# audit of what option B newly allows.
$jl = @(if (Test-Path "$fx\coord\journal.jsonl") { Get-Content "$fx\coord\journal.jsonl" | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } })
$jr = @($jl | Where-Object { "$($_.event)" -eq 'slot-git-refused' -and "$($_.resource)" -eq 'slot:brivio:task-4' -and "$($_.session)" -eq $appB -and "$($_.holderSession)" -eq $appA -and "$($_.holderLease)" -eq 'L4' })
Check 'D2: a refusal is journalled as slot-git-refused (who, slot, holder, lease)' ($jr.Count -ge 1) "refused lines: $(@($jl | Where-Object { "$($_.event)" -eq 'slot-git-refused' }).Count)"
$jh = @($jl | Where-Object { "$($_.event)" -eq 'slot-git-holder' -and "$($_.resource)" -eq 'slot:brivio:task-4' -and "$($_.session)" -eq $appA -and "$($_.op)" -eq 'reset' })
Check 'D2: the holder''s own reset is journalled as slot-git-holder' ($jh.Count -ge 1) "holder lines: $(@($jl | Where-Object { "$($_.event)" -eq 'slot-git-holder' }).Count)"
# A refused call does not bind its chat to the lease it was refused on.
$sc5 = try { ((Get-Content "$lr\task-5.json.chat" -Raw) | ConvertFrom-Json).chats } catch { @() }
Check 'D2: a refused chat is not bound to the lease it was refused on' (@($sc5) -notcontains $chatZ) "task-5 chats: $(@($sc5) -join ',')"
# The machine-wide chat hint is VS Code's (its lease's `chat` comes from it): a CLI/app payload never writes it,
# or an app session id would end up as a VS Code lease's renting chat.
$hint = "$fx\coord\chats\.last.json"
Remove-Item -LiteralPath $hint -Force -ErrorAction SilentlyContinue
$null = HookAs $Guard 'git status' $appA '' -Cli
Check 'D2: a CLI/app payload does not write the machine-wide chat hint' (-not (Test-Path -LiteralPath $hint)) $(if (Test-Path -LiteralPath $hint) { Get-Content -LiteralPath $hint -Raw } else { '' })
$null = HookAs $Guard 'git status' $chatZ ''
Check 'D2: a VS Code payload still writes the chat hint' ((Test-Path -LiteralPath $hint) -and ((Get-Content -LiteralPath $hint -Raw) -match [regex]::Escape($chatZ))) ''
# The owner's command-ticket (the one sanctioned override of a HARD block) covers a D2 refusal too.
$ctLibT = Join-Path (Split-Path $Guard) 'lib\CommandTicket.ps1'
if (Test-Path -LiteralPath $ctLibT) {
  $rulesD2 = Join-Path $fx 'rules'; New-Item -ItemType Directory -Force $rulesD2 | Out-Null
  $prevRules = $env:CODAI_RULES_DIR; $env:CODAI_RULES_DIR = $rulesD2
  try {
    . $ctLibT
    Initialize-CommandTicketKey -Dir $rulesD2 | Out-Null
    $tc = "git -C `"$s4`" checkout main"
    New-CommandTicket -Match ([regex]::Escape($tc)) -Hours 1 -Reason 'suite' -Dir $rulesD2 | Out-Null
    $r = HookAs $Guard $tc $appB
    Check 'D2: an owner command-ticket authorises one refused slot op' (-not $r.deny) $r.out
  } finally { $env:CODAI_RULES_DIR = $prevRules }
} else { Check 'D2: command-ticket lib present beside the guard' $false $ctLibT }
# Mutations: D2's refusal disabled -> every 'slot-holder' case gets through; option B's approval disabled ->
# the holder's own reset is refused again by the generic rule.
$srcD2 = [IO.File]::ReadAllText($Guard)
foreach ($mu in @(
    @{ n = 'slot-holder'; from = 'if ($d2Refuse.Count) {'; to = 'if ($false) {' },
    @{ n = 'holder-allowed'; from = '$script:CmdRulesG = -join $d2Chars'; to = '$script:CmdRulesG = $cmd' })) {
  if (([regex]::Matches($srcD2, [regex]::Escape($mu.from))).Count -lt 1) { Check "mutation $($mu.n) anchor present" $false 'anchor not found'; continue }
  $mut = "$fx\guard-mut-$($mu.n).ps1"
  [IO.File]::WriteAllText($mut, $srcD2.Replace($mu.from, $mu.to))
  if (Test-Path (Join-Path (Split-Path $Guard) 'lib')) { Copy-Item (Join-Path (Split-Path $Guard) 'lib') "$fx\lib" -Recurse -Force -ErrorAction SilentlyContinue }
  if ($mu.n -eq 'slot-holder') {
    $still = @($d2 | Where-Object { $_.rule -eq 'slot-holder' } | Where-Object { (HookAs $mut $_.c $_.sid $_.cwd -Cli:([bool]$_.cli)).deny } | ForEach-Object { $_.n })
    Check "mutation 'slot-holder' is caught (D2 disabled -> its cases get through)" ($still.Count -eq 0) "still refused: $($still -join '; ')"
  } else {
    $r = HookAs $mut "cd `"$s4`"; git reset --hard origin/main" $appA
    Check "mutation 'holder-allowed' is caught (no approval -> the holder's reset is refused again)" $r.deny $r.out
  }
}

# mutation tests: disable one rule -> its block cases must flip to allowed
$src = [IO.File]::ReadAllText($Guard)
$mutations = [ordered]@{
  'lease-delete' = @('if ($hitsSlot -or $hitsParent) {', 'if ($false) {')
  'raw-add'      = @("if (`$cmd -match '\bgit\b[^;|&]*\bworktree\s+add\b' -and `$cmd -notmatch '(?i)(worktree|agentq|deploy-clean)\.ps1') {", 'if ($false) {')
  'raw-remove'   = @("if (`$cmd -match '\bgit\b[^;|&]*\bworktree\s+(remove|move)\b' -and", 'if ($false -and')
  'node-delete'  = @("'\bgcloud\s+compute\s+instances\s+delete\b[^\r\n]*(--filter|\bbulk\b|codai1-(?!(stock-?probe|bake|sandbox|test|selftest|probe)\b))'", "'zzNEVERMATCHzz'")
  'startproc-hide' = @('if (Test-VisibleConsoleSpawn $spText $spNames) {', 'if ($false) {')
  'cmdstart-hide'  = @('cmd(\.exe)?\b[^\r\n;|&]{0,80}?\s/c\s+', 'zzNEVERMATCHzz')
  'pyw-hide'       = @("if (`$pyProg -like 'pythonw*') {", 'if ($false) {')
  'schtask-hide'   = @('if ($schPos.Success) {', 'if ($false) {')
  'taskaction-hide' = @('if ($regPos.Success) {', 'if ($false) {')
  'cim-hide'       = @('if ($cimM.Success) {', 'if ($false) {')
  'wmic-hide'      = @('if ($wmicM.Success) {', 'if ($false) {')
  'nested-hide'    = @('if ($ncM.Success) {', 'if ($false) {')
}
foreach ($m in $mutations.Keys) {
  $from, $to = $mutations[$m]
  $n = ([regex]::Matches($src, [regex]::Escape($from))).Count
  if ($n -lt 1) { Check "mutation $m anchor present" $false "anchor not found"; continue }
  $mut = "$fx\guard-mut-$m.ps1"
  [IO.File]::WriteAllText($mut, $src.Replace($from, $to))
  # the mutated guard must reference lib\ beside it like the real one
  if (Test-Path (Join-Path (Split-Path $Guard) 'lib')) { Copy-Item (Join-Path (Split-Path $Guard) 'lib') "$fx\lib" -Recurse -Force -ErrorAction SilentlyContinue }
  $killed = $true
  foreach ($k in $cases.Keys) {
    $c = $cases[$k]
    if ($c.rule -ne $m) { continue }
    if ($c.flag) { if (Flags $mut $c.cmd) { $killed = $false } } elseif (Blocks $mut $c.cmd) { $killed = $false }
  }
  Check "mutation '$m' is caught by the tests (rule disabled -> its cases stop being flagged)" $killed
}
Remove-Item Env:CODAI_WT_ROOT, Env:AGENTQ_HOME -ErrorAction SilentlyContinue
cmd /c rmdir /s /q "`"$fx`"" 2>$null
if ($fails) { Write-Host "$fails FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
