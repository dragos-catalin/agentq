# Tests for hook-pre.ps1 (single preToolUse dispatcher), spawned EXACTLY as VS Code does it:
# powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command <script>  (extension.js J8a).
# Asserts guard-tooluse AND guard-rules-surface decisions survive the dispatcher in both dialects, that
# the AXIOM gate runs in-process exactly when a repo has its own profile and no gate hook of its own,
# and (ADR 0009 stage 0) that the cost log and the chat keep-alive work without changing a decision.
# Hermetic: every cwd is a throwaway repo under %TEMP% and the agentq state folder is a temp one.
#
# Two layouts:
#  * installed (this file next to hook-pre.ps1 in ~/.copilot/hooks, or -Hook <path>): the real sibling
#    guards are used. This is the parity suite to run before and after any hook change.
#  * repository / CI (-Hooks <repo>/ps/hooks, the default from ps/tests): the repository does not carry
#    the rules-surface guard or the signal script (they belong to the machine's trust surface), so the
#    dispatcher and guard-tooluse.ps1 are staged in a temp folder with a stand-in rules-surface guard that
#    denies the same two paths these cases use, with the same contract (stderr + exit 2).
# The AXIOM cases need the `axiom` command; without it they are reported as SKIP.
# Exit 1 on any failure.
param([string]$Hook, [string]$Hooks)
$fail = 0
$stage = $null
$installedHook = Join-Path $PSScriptRoot 'hook-pre.ps1'
if (-not $Hook) {
  if ($Hooks) { $Hook = Join-Path $Hooks 'hook-pre.ps1' }
  elseif (Test-Path -LiteralPath $installedHook) { $Hook = $installedHook }
  else { $Hook = Join-Path $PSScriptRoot '..\hooks\hook-pre.ps1' }
}
$Hook = (Resolve-Path -LiteralPath $Hook).Path
$hookDir = Split-Path -Parent $Hook
if (-not (Test-Path -LiteralPath (Join-Path $hookDir 'guard-rules-surface.ps1'))) {
  $stage = Join-Path $env:TEMP ("hook-pre-stage-{0}" -f [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Force -Path $stage
  Copy-Item -LiteralPath $Hook, (Join-Path $hookDir 'guard-tooluse.ps1'), (Join-Path $hookDir 'guard-dev-vm.ps1') -Destination $stage
  $standIn = @'
# Stand-in for the machine's rules-surface guard (test only): same contract, two protected folders.
$raw = ''; try { $raw = [Console]::In.ReadToEnd() } catch { }
if ($raw -match '(?i)\.copilot[\\/]+hooks[\\/]|\.claude[\\/]+rules[\\/]') {
  [Console]::Error.WriteLine('REFUSED by rule codai.floor.self-modify-trust-surface (stand-in guard): agents may not modify the trust surface.')
  exit 2
}
exit 0
'@
  [IO.File]::WriteAllText((Join-Path $stage 'guard-rules-surface.ps1'), $standIn)
  # Countable stand-in (same contract: allow, exit 0): one line per invocation, so the F2 cases can
  # assert SPAWN COUNT instead of timing.
  $sigStandIn = @'
$sigLog = $env:HOOKCOST_SIGNAL_LOG
if ($sigLog) { try { [IO.File]::AppendAllText($sigLog, "sig`n") } catch { } }
exit 0
'@
  [IO.File]::WriteAllText((Join-Path $stage 'copilot-signal.ps1'), $sigStandIn)
  $Hook = Join-Path $stage 'hook-pre.ps1'
  Write-Host "  layout: repository (staged in $stage with a stand-in rules-surface guard)"
} else { Write-Host "  layout: installed ($hookDir)" }
$hook = $Hook
$hasAxiom = Test-Path -LiteralPath (Join-Path $env:APPDATA 'npm\axiom.cmd')
# The BLOCKING gate mode is pinned by two fixtures below. axiom 3 renamed it "deny" -> "enforce" and rejects the old
# name with ERR_INVALID_PROFILE, which the gate turns into a deny of EVERY write (measured 2026-12-24, axiom 3.0.0:
# five checks red, "a write the profile allows" denied). Use the name the installed gate accepts.
$denyMode = 'deny'
if ($hasAxiom) {
  $axv = "$(& (Join-Path $env:APPDATA 'npm\axiom.cmd') --version 2>$null | Select-Object -First 1)".Trim()
  if ($axv -match '^(\d+)\.' -and [int]$Matches[1] -ge 3) { $denyMode = 'enforce' }
}
$coord = Join-Path $env:TEMP ("hook-pre-coord-{0}" -f [guid]::NewGuid().ToString('N'))
$oldHome = $env:AGENTQ_HOME; $oldWt = $env:CODAI_WT_ROOT
$env:AGENTQ_HOME = $coord
function Invoke-Hook([hashtable]$p) {
  $tmp = Join-Path $env:TEMP ("hook-pre-in-{0}.json" -f [guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($tmp, ($p | ConvertTo-Json -Compress -Depth 6), [Text.UTF8Encoding]::new($false))
  # stdout is read as raw UTF-8 bytes: that is what the harness receives
  $psi = [Diagnostics.ProcessStartInfo]::new('cmd.exe', "/d /c `"powershell.exe -ExecutionPolicy Bypass -NoProfile -NoLogo -Command $hook < `"$tmp`" 2>NUL`"")
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
  $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
  $pr = [Diagnostics.Process]::Start($psi); $o = $pr.StandardOutput.ReadToEnd(); $pr.WaitForExit()
  Remove-Item $tmp -Force -ErrorAction SilentlyContinue
  [pscustomobject]@{ Out = $o; Rc = $pr.ExitCode }
}
function Get-Decision($r) { if ($r.Out -match '"permissionDecision":"deny"') { 'deny-json' } elseif ($r.Rc -ne 0) { 'deny-exit' } elseif ($r.Out -match '"additionalContext"') { 'allow-context' } else { 'allow' } }
function Case($name, [hashtable]$p, [string]$expect, [string]$match) {
  $r = Invoke-Hook $p
  $got = Get-Decision $r
  $why = if ($got -ne $expect) { "expected $expect, got $got rc=$($r.Rc)" } elseif ($match -and $r.Out -notmatch $match) { "stdout does not match /$match/" } else { '' }
  if ($why) { Write-Host "  FAIL  $name ($why)"; $script:fail++ } else { Write-Host "  ok    $name" }
}
function Ok([bool]$c, [string]$name, [string]$detail = '') { if ($c) { Write-Host "  ok    $name" } else { Write-Host "  FAIL  $name $detail"; $script:fail++ } }
# A valid owner-issued ticket (rules-ticket.ps1 -Issue) makes a trust-surface write LEGAL by design, so a
# deny case must not depend on whether a ticket happens to be open while the suite runs. These two cases
# point the guard at an EMPTY rules dir (no ticket) for their duration: the assertion is about the GUARD,
# not about the ambient ticket. Without this the suite fails on a machine that legitimately holds one
# (observed 2026-11-24: "expected deny-json, got allow rc=0" for both).
$noTicketDir = Join-Path $env:TEMP ("hook-pre-noticket-{0}" -f [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Force -Path $noTicketDir
$savedRulesDir = $env:CODAI_RULES_DIR
function With-NoTicket([scriptblock]$Body) {
  $env:CODAI_RULES_DIR = $noTicketDir
  try { & $Body }
  finally {
    if ($null -ne $savedRulesDir) { $env:CODAI_RULES_DIR = $savedRulesDir }
    else { Remove-Item Env:CODAI_RULES_DIR -ErrorAction SilentlyContinue }
  }
}
# Throwaway repos. `Profile` = the repo's own AXIOM gate profile (none = the user-level one applies);
# `RepoHook` = the repo registers the gate as its own preToolUse hook (then hook-pre must NOT run it).
$fxRoot = Join-Path $env:TEMP ("hook-pre-fx-{0}" -f [guid]::NewGuid().ToString('N'))
function New-Repo([string]$name, [string]$profileJson, [switch]$RepoHook) {
  $root = Join-Path $fxRoot $name
  $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.git'), (Join-Path $root '.axiom'), (Join-Path $root 'blocked')
  if ($profileJson) { [IO.File]::WriteAllText((Join-Path $root '.axiom\gate-profile.json'), $profileJson) }
  if ($RepoHook) {
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $root '.github\hooks')
    [IO.File]::WriteAllText((Join-Path $root '.github\hooks\axiom-gate.json'), '{"version":1,"hooks":{"preToolUse":[{"type":"command","powershell":"axiom.cmd gate --stdin --fail-open --format auto; exit $LASTEXITCODE","timeoutSec":15}]}}')
  }
  $root
}
function Gate-Wrote([string]$root) { @(Get-ChildItem (Join-Path $root '.axiom') -Force | Where-Object { $_.Name -ne 'gate-profile.json' }).Count -gt 0 }
function Cost-Lines { @(Get-ChildItem -LiteralPath (Join-Path $coord 'hooks') -Filter 'cost-*.jsonl' -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }) }
try {
  $plain = New-Repo 'plain' '{"deny":["blocked/**"]}' -RepoHook     # the repo's own hook runs the gate
  # 2026-12-01: the MODE is pinned here on purpose. The machine-global profile is `"mode": "warn"`
  # (the owner's D-40 decision, 2026-10-19), so a fixture that only lists `deny` is DOWNGRADED and the
  # three deny cases reported `allow-context` forever - a red suite that said nothing about hook-pre.
  # Pinning the mode keeps the case hermetic (it tests hook-pre's deny pass-through, not the machine's
  # policy) and still fails if the dispatcher stops passing a deny on.
  $own = New-Repo 'own' ('{"mode":"' + $denyMode + '","deny":["blocked/**"]}')     # own profile, no repo hook: hook-pre runs the gate
  $warn = New-Repo 'warn' '{"deny":["blocked/**"],"mode":"warn"}'
  $forcePush = 'git push' + ' --force origin main'
  $addAll = 'git add' + ' -A'
  $surface = "$env:USERPROFILE\.copilot\hooks\zz-test.json"

  # --- guards (no gate involved: the repo registers its own gate hook) ---
  $vs = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $plain }
  Case 'VS Code read_file is allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
  Case 'VS Code benign terminal command is allowed' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = 'git status' } }) 'allow'
  Case 'VS Code soft guard rule (stage everything) only warns since 2026-10-19: allowed' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $addAll } }) 'allow'
  Case 'VS Code HARD guard rule (force push) arrives as JSON + exit 0' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
  With-NoTicket { Case 'VS Code guard-rules-surface deny arrives as JSON + exit 0' ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = $surface; content = '{}' } }) 'deny-json' }
  Case 'VS Code ordinary repo write is allowed' ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$plain\x.txt"; content = 'x' } }) 'allow'
  Case 'CLI toolArgs string is inspected: soft rule allowed' @{ toolName = 'bash'; toolArgs = (@{ command = $addAll } | ConvertTo-Json -Compress); cwd = $plain } 'allow'
  Case 'CLI toolArgs string is inspected: HARD rule denied by exit code' @{ toolName = 'bash'; toolArgs = (@{ command = $forcePush } | ConvertTo-Json -Compress); cwd = $plain } 'deny-exit'
  # An owner rules ticket covering the path makes the write LEGAL by design, so this case must
  # run against a rules dir that carries no ticket - otherwise it reports a false failure.
  With-NoTicket { Case 'CLI rules-surface write is denied' @{ toolName = 'str_replace'; toolArgs = (@{ path = "$env:USERPROFILE\.claude\rules\zz.md"; old_str = 'a'; new_str = 'b' } | ConvertTo-Json -Compress); cwd = $plain } 'deny-exit' }
  Case 'malformed payload is allowed (fail open, no crash)' @{ junk = 1 } 'allow'

  # --- AXIOM gate in-process (repo with its own profile) ---
  if ($hasAxiom) {
    Case 'repo registers its own gate hook: hook-pre does not run the gate' ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$plain\blocked\x.txt"; content = 'x' } }) 'allow'
    if (Gate-Wrote $plain) { Write-Host '  FAIL  repo registers its own gate hook: the gate ran anyway (it left files in .axiom)'; $fail++ } else { Write-Host '  ok    ... and the gate left nothing in that repo' }
    $vo = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $own }
    Case 'own profile, no repo hook: gate deny arrives as JSON + exit 0' ($vo + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$own\blocked\x.txt"; content = 'x' } }) 'deny-json' 'AXIOM GATE DENY path\.deny'
    Case 'own profile, no repo hook: a write the profile allows is allowed' ($vo + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$own\ok.txt"; content = 'x' } }) 'allow'
    Case 'own profile, no repo hook: read tools are not judged' ($vo + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$own\blocked\x.txt" } }) 'allow'
    Case 'own profile, no repo hook: a HARD guard deny still wins' ($vo + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
    With-NoTicket { Case 'own profile, no repo hook: rules-surface deny still wins' ($vo + @{ tool_name = 'create_file'; tool_input = @{ filePath = $surface; content = '{}' } }) 'deny-json' 'self-modify-trust-surface' }
    Case 'own profile, no repo hook, CLI dialect: the gate answer is passed on' @{ toolName = 'create'; toolArgs = (@{ path = "$own\blocked\y.txt"; file_text = 'x' } | ConvertTo-Json -Compress); cwd = $own } 'deny-json' 'path\.deny'
    $vw = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $warn }
    Case 'warn-mode profile: allowed, the warning reaches the model as additionalContext' ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\x.txt"; content = 'x' } }) 'allow-context' 'AXIOM GATE WARN path\.deny'
    $ro = "$([char]0x219)$([char]0x21B)$([char]0x103)"   # s-comma, t-comma, a-breve: outside ASCII and outside the OEM code page
    Case 'non-ASCII path reaches the gate and comes back byte for byte' ($vw + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$warn\blocked\$ro.txt"; content = 'x' } }) 'allow-context' ([regex]::Escape("blocked/$ro.txt"))
  } else { Write-Host '  SKIP  9 AXIOM gate cases (the axiom command is not installed on this machine)' }

  # --- F1/F2 (2026-11-23): the read fast path skips the AXIOM gate and the signal script ---
  # Contract: hook-pre.ps1 must not run the path/command-based AXIOM gate for a tool that can only READ
  # (it could never deny one - see "read tools are not judged" above), and must not invoke
  # copilot-signal.ps1 when there is nothing to signal. Proven by a SPAWN observable, never by timing:
  # the gate leaves a trace in its own repo when it judges a denied write, and the staged signal stand-in
  # appends one line per invocation. The write case is a MUTATION check - it proves the read assertion can
  # fail (if the gate stopped leaving a trace, or the read started running the gate).
  if ($hasAxiom) {
    # Mode pinned for the same reason as the `own` fixture above: the global profile is warn (D-40), and
    # the F1 mutation check must observe a real deny or it cannot prove the read fast path skips the gate.
    $ro = New-Repo 'ro' ('{"mode":"' + $denyMode + '","deny":["blocked/**"]}')
    $vr = @{ hook_event_name = 'PreToolUse'; session_id = 'test-hook-pre'; cwd = $ro }
    Case 'F1 read: a read-only tool in a repo whose gate judges writes is allowed' ($vr + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$ro\blocked\x.txt" } }) 'allow'
    Ok (-not (Gate-Wrote $ro)) 'F1 read: the AXIOM gate was NOT run for the read-only call (no trace in .axiom)' "trace=$(if (Gate-Wrote $ro) { 'present' } else { 'none' })"
    Case 'F1 write (mutation check): the same repo still judges a write' ($vr + @{ tool_name = 'create_file'; tool_input = @{ filePath = "$ro\blocked\x.txt"; content = 'x' } }) 'deny-json' 'AXIOM GATE DENY path\.deny'
    Ok (Gate-Wrote $ro) 'F1 write: the write DID reach the gate, so the read assertion is sensitive'
  } else { Write-Host '  SKIP  4 F1 cases (the axiom command is not installed on this machine)' }
  if ($stage) {
    $sigLog = Join-Path $coord 'signal.log'
    [IO.File]::WriteAllText($sigLog, '')
    $env:HOOKCOST_SIGNAL_LOG = $sigLog
    function Sig-Count { if (Test-Path $sigLog) { @(Get-Content -LiteralPath $sigLog | Where-Object { $_ }).Count } else { 0 } }
    $n0 = Sig-Count
    Case 'F2 read: a read-only call with no live ask is allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
    Ok ((Sig-Count) -eq $n0) "F2 read: the signal script was NOT invoked (count stayed $n0)" "now=$(Sig-Count)"
    $null = Invoke-Hook ($vs + @{ tool_name = 'vscode_askQuestions'; tool_input = @{ questions = @(@{ header = 'hc'; question = 'q' }) } })
    Ok ((Sig-Count) -eq $n0 + 1) 'F2 ask: askQuestions DOES invoke the signal script (the ask is still announced)'
    $askDir = Join-Path $HOME '.codai\signal-ask'
    $askMark = Join-Path $askDir 'test-hook-pre.ask'
    New-Item -ItemType Directory -Force -Path $askDir | Out-Null
    [IO.File]::WriteAllText($askMark, 'x')
    $n2 = Sig-Count
    Case 'F2 cancel: with a live ask mark a non-ask call is still allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
    Ok ((Sig-Count) -eq $n2 + 1) 'F2 cancel: a live ask mark still invokes the script on the next call (the reset is preserved)'
    Remove-Item $askMark -Force -ErrorAction SilentlyContinue
    Remove-Item Env:HOOKCOST_SIGNAL_LOG -ErrorAction SilentlyContinue
  } else { Write-Host '  SKIP  4 F2 cases (installed layout: the real signal script runs and its spawns are not countable here)' }

  # --- cost log (ADR 0009 stage 0, OQ-012): one line per call, never changes a decision ---
  $cl = @(Cost-Lines)
  $allowLine = $cl | Where-Object { $_.tool -eq 'read_file' -and -not $_.deny } | Select-Object -First 1
  $denyLine = $cl | Where-Object { $_.tool -eq 'run_in_terminal' -and $_.deny } | Select-Object -First 1
  Ok ($cl.Count -ge 10) 'cost log: one line per hook call so far' "lines=$($cl.Count)"
  Ok ($allowLine -and $allowLine.ms -ge 0 -and $allowLine.session -eq 'test-hook-pre' -and $allowLine.ts) 'cost log: an allowed call has ts, ms, tool, session and deny=false' ($allowLine | ConvertTo-Json -Compress)
  Ok ($allowLine -and $allowLine.startMs -ge 0 -and [double]$allowLine.startMs -lt 5000) 'cost log: startMs (call to script start) is a plausible number' ($allowLine | ConvertTo-Json -Compress)
  Ok ([bool]$denyLine) 'cost log: a denied call is logged with deny=true'
  # 2026-11-25: the resident server runs this script inside its own process (resident-server.ps1), so
  # GetCurrentProcess().StartTime is SERVER UPTIME - the field reached 12 951 812 ms while ms stayed ~100.
  # A caller-supplied receipt time must win. One hour back is not a value any process start can produce,
  # so this case can only pass if the marker really is the origin.
  $env:CODAI_HOOK_REQUEST_MS = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - 3600000).ToString()
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  Remove-Item Env:CODAI_HOOK_REQUEST_MS -ErrorAction SilentlyContinue
  $marked = @(Cost-Lines) | Where-Object { $null -ne $_.startMs } | Select-Object -Last 1
  Ok ($marked -and [double]$marked.startMs -ge 3500000 -and [double]$marked.startMs -lt 4000000) 'cost log: CODAI_HOOK_REQUEST_MS is the origin of startMs (not the process start)' ($marked | ConvertTo-Json -Compress)
  # 2026-11-26: a HOST runs this script in its own process, where GetCurrentProcess().StartTime is the
  # HOST's uptime - the field reached 318 162 h/day in `agentq slo` that way (>1420x). With the resident
  # marker set and NO receipt time the field must be null (the header's contract), never the host uptime.
  $env:CODAI_HOOK_RESIDENT = '1'
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  Remove-Item Env:CODAI_HOOK_RESIDENT -ErrorAction SilentlyContinue
  $residentLine = @(Cost-Lines) | Select-Object -Last 1
  Ok ($residentLine -and $null -eq $residentLine.startMs -and $residentLine.tool -eq 'read_file') 'cost log: resident marker with no receipt time writes startMs null (never the host uptime)' ($residentLine | ConvertTo-Json -Compress)
  # 2026-11-27: the process-start branch must FAIL CLOSED too. A warm process that is neither the
  # resident host nor a per-call spawn used to record ITS OWN UPTIME as startMs (2026-11-26: rows of
  # 83-104 million ms = 23-29 h). Squeezing the freshness bound to a millisecond makes the real (fresh)
  # child 'stale', so the field must be null; remove the age check and this line carries a number.
  $env:CODAI_HOOK_MAX_AGE_MS = '1'
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  Remove-Item Env:CODAI_HOOK_MAX_AGE_MS -ErrorAction SilentlyContinue
  $staleLine = @(Cost-Lines) | Select-Object -Last 1
  Ok ($staleLine -and $null -eq $staleLine.startMs -and $staleLine.tool -eq 'read_file') 'cost log: a process older than the freshness bound writes startMs null (fail closed, never an uptime)' ($staleLine | ConvertTo-Json -Compress)
  Ok (@($cl | Where-Object { $_.tool -eq 'bash' -and $_.deny }).Count -ge 1) 'cost log: the CLI dialect (exit-code deny) is logged too'
  # Re-read: the cases above (the marker case included) write lines AFTER $cl was captured.
  $n0 = @(Cost-Lines).Count
  $probe = @(
    @{ name = 'allow'; p = ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) },
    @{ name = 'hard deny'; p = ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) },
    @{ name = 'rules-surface deny'; p = ($vs + @{ tool_name = 'create_file'; tool_input = @{ filePath = $surface; content = '{}' } }) },
    @{ name = 'CLI deny'; p = @{ toolName = 'bash'; toolArgs = (@{ command = $forcePush } | ConvertTo-Json -Compress); cwd = $plain } }
  )
  $with = @($probe | ForEach-Object { $r = Invoke-Hook $_.p; "$(Get-Decision $r)|$($r.Rc)|$($r.Out.Trim())" })
  $env:AGENTQ_NO_HOOK_COST = '1'
  $without = @($probe | ForEach-Object { $r = Invoke-Hook $_.p; "$(Get-Decision $r)|$($r.Rc)|$($r.Out.Trim())" })
  Remove-Item Env:AGENTQ_NO_HOOK_COST
  Ok ((Compare-Object $with $without).Count -eq 0) 'cost log on vs off: decision, exit code and stdout are identical for allow / hard deny / rules-surface deny / CLI deny' (($with + '---' + $without) -join "`n")
  Ok (@(Cost-Lines).Count -eq $n0 + $probe.Count) 'AGENTQ_NO_HOOK_COST=1 writes no line (and with it on, exactly one per call)' "now=$(@(Cost-Lines).Count) expected=$($n0 + $probe.Count)"
  # ROUND 4 (2026-11-28): the ledger named only the VS Code TOOL, so a day file could hold 10 463
  # run_in_terminal rows and still not answer what an agentq `status` costs beside a `land`. The verb is
  # now recorded for the tools that run a command. One case per shape that MUST be recognised, and the
  # negatives that must stay EMPTY - a field that guesses is worse than one that is absent.
  $verbCases = @(
    @{ n = 'verb directly after the installed script path'; c = 'pwsh -NoProfile -File C:\Users\x\.copilot\bin\agentq.ps1 since -Hours 4'; w = 'since' },
    @{ n = 'verb after the repo script path'; c = 'pwsh -File E:\gh\agentq\ps\bin\agentq.ps1 status -All'; w = 'status' },
    @{ n = 'a QUOTED script path (escaped quotes in the payload)'; c = 'pwsh -NoProfile -File "C:\bin\agentq.ps1" lease -Role scratch'; w = 'lease' },
    @{ n = 'the -v2 copy'; c = 'pwsh -File .\ps\bin\agentq-v2.ps1 land -Branch x'; w = 'land' },
    @{ n = 'the node entry point'; c = 'node dist/cli.mjs log --tail 20'; w = 'log' },
    @{ n = 'uppercase is normalised'; c = 'pwsh -File C:\bin\agentq.ps1 SINCE'; w = 'since' },
    @{ n = 'a command of another tool leaves it empty'; c = 'git status --porcelain'; w = '' },
    @{ n = 'naming the script without running a verb leaves it empty'; c = 'Get-Item E:\gh\agentq\ps\bin\agentq.ps1'; w = '' },
    @{ n = 'a flag before the verb is not guessed through'; c = 'pwsh -File C:\bin\agentq.ps1 -Purpose x land'; w = '' }
  )
  foreach ($vc in $verbCases) {
    [void](Invoke-Hook ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $vc.c } }))
    $got = [string](@(Cost-Lines) | Select-Object -Last 1).verb
    Ok ($got -eq $vc.w) ("cost log: verb recorded for " + $vc.n) ("got='$got' want='$($vc.w)'")
  }
  # A read tool has no command in its payload; the field must still exist, empty.
  [void](Invoke-Hook ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }))
  $readVerb = @(Cost-Lines) | Select-Object -Last 1
  Ok ($readVerb.tool -eq 'read_file' -and [string]$readVerb.verb -eq '') 'cost log: a tool that runs no command carries the field, empty (never a guess)' ($readVerb | ConvertTo-Json -Compress)
  # One shape for every parser: sat-report.ps1 / agentq-slo.mjs read this file by regex, so a line
  # WITHOUT the field is what would break them silently.
  Ok (@(@(Cost-Lines) | Where-Object { $null -eq $_.verb }).Count -eq 0) 'cost log: EVERY line of this run carries the verb field (empty string, never missing)'
  # an unwritable log location must not fail or change the call
  $blocked = Join-Path $env:TEMP ("hook-pre-nodir-{0}" -f [guid]::NewGuid().ToString('N'))
  [IO.File]::WriteAllText($blocked, 'a file where the state folder should be')
  $env:AGENTQ_HOME = $blocked
  Case 'cost log cannot be written (state folder is a file): the call is still allowed' ($vs + @{ tool_name = 'read_file'; tool_input = @{ filePath = "$plain\README.md" } }) 'allow'
  Case 'cost log cannot be written: a HARD deny still arrives' ($vs + @{ tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
  $env:AGENTQ_HOME = $coord
  Remove-Item $blocked -Force -ErrorAction SilentlyContinue

  # --- chat keep-alive through the dispatcher (OQ-001): a chat that works in a leased slot is bound to it ---
  $wt = Join-Path $fxRoot 'wt'; $env:CODAI_WT_ROOT = $wt
  $slot = Join-Path $wt 'repo\task-1'
  $null = New-Item -ItemType Directory -Force -Path $slot, (Join-Path $coord 'leases\repo')
  $leaseFile = Join-Path $coord 'leases\repo\task-1.json'
  [IO.File]::WriteAllText($leaseFile, (@{ leaseId = 'abc12345'; repo = 'repo'; slot = 'task-1'; role = 'task'; path = $slot; session = 's'; purpose = 'p' } | ConvertTo-Json -Compress))
  [IO.File]::WriteAllText("$leaseFile.hb", '')
  Case 'chat keep-alive: an edit inside a leased slot is allowed as before' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'replace_string_in_file'; tool_input = @{ filePath = "$slot\a.txt"; oldString = 'a'; newString = 'b' } }) 'allow'
  Ok ((Test-Path "$leaseFile.chat") -and (Get-Content "$leaseFile.chat" -Raw) -match 'chat-x') 'chat keep-alive: the chat is bound to the lease'
  [IO.File]::SetLastWriteTimeUtc("$leaseFile.chat", [DateTime]::UtcNow.AddHours(-2))
  Case 'chat keep-alive: a later unrelated call of that chat is allowed as before' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'run_in_terminal'; tool_input = @{ command = 'git status' } }) 'allow'
  # 2026-11-19 (ideas 1+7): <lease>.json.chat ages with the WORK clock - "the chat is busy" is not
  # "someone works in this slot". Only a call that NAMES the slot refreshes it, so the grace expires
  # once the chat stops working there (17 leases sat idle 5-7 h, none stale, while a bound chat was
  # fresh). These cases lock the contract in BOTH directions.
  Ok (([DateTime]::UtcNow - (Get-Item "$leaseFile.chat").LastWriteTimeUtc).TotalMinutes -ge 90) 'chat keep-alive: an unrelated call does NOT refresh the lease (the chat is busy elsewhere)'
  [IO.File]::SetLastWriteTimeUtc("$leaseFile.chat", [DateTime]::UtcNow.AddHours(-2))
  Case 'chat keep-alive: a DENIED call of that chat is still denied' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'run_in_terminal'; tool_input = @{ command = $forcePush } }) 'deny-json' 'Force-push'
  Ok (([DateTime]::UtcNow - (Get-Item "$leaseFile.chat").LastWriteTimeUtc).TotalMinutes -ge 90) 'chat keep-alive: a denied unrelated call does not refresh it either'
  [IO.File]::SetLastWriteTimeUtc("$leaseFile.chat", [DateTime]::UtcNow.AddHours(-2))
  Case 'chat keep-alive: a call that NAMES the slot is allowed as before' (@{ hook_event_name = 'PreToolUse'; session_id = 'chat-x'; cwd = $plain; tool_name = 'replace_string_in_file'; tool_input = @{ filePath = "$slot\a.txt"; oldString = 'a'; newString = 'b' } }) 'allow'
  Ok (([DateTime]::UtcNow - (Get-Item "$leaseFile.chat").LastWriteTimeUtc).TotalMinutes -lt 2) 'chat keep-alive: a call that names the slot DOES refresh it (the work clock)'
}
finally {
  Remove-Item $fxRoot -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item $coord -Recurse -Force -ErrorAction SilentlyContinue
  if ($noTicketDir) { Remove-Item $noTicketDir -Recurse -Force -ErrorAction SilentlyContinue }
  if ($null -ne $savedRulesDir) { $env:CODAI_RULES_DIR = $savedRulesDir } else { Remove-Item Env:CODAI_RULES_DIR -ErrorAction SilentlyContinue }
  if ($stage) { Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue }
  if ($null -ne $oldHome) { $env:AGENTQ_HOME = $oldHome } else { Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue }
  if ($null -ne $oldWt) { $env:CODAI_WT_ROOT = $oldWt } else { Remove-Item Env:CODAI_WT_ROOT -ErrorAction SilentlyContinue }
}
if ($fail) { Write-Host "$fail failure(s)"; exit 1 }
Write-Host 'all hook-pre cases passed'
exit 0
