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
