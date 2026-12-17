# dev-ssh - run ONE remote command on a devcloud workspace VM over Identity-Aware Proxy (IAP).
#
# WHY THIS EXISTS (measured 2026-12-17, live on ws-codai):
#   Agents reported "gcloud compute ssh on devcloud VMs is not functional". Reproduced: the plain
#   command is unusable in a non-interactive context on this machine, in three distinct ways:
#     E1  `gcloud compute ssh ws-codai ... --command "echo ok"`      -> remote output ARRIVES, then the
#         process never exits (still alive after 90 s; had to be killed). Success looks like a hang.
#     E2  + `--ssh-flag=-batch`                                       -> exit 0 in 20 s. Works.
#     E3  + Linux-style `--ssh-flag=-o BatchMode=yes ...`             -> `plink: unknown option "-o"`,
#         exit 1: the backend on Windows here is plink
#         (`...\google-cloud-sdk\bin\sdk\plink.exe`), NOT OpenSSH, and `-o` breaks plink.
#     E4  same with every PuTTY dir removed from PATH                 -> still plink (the SDK uses its
#         own bundled copy), so PATH filtering cannot force OpenSSH.
#   On top of that, an idle workspace VM is SUSPENDED between jobs, and a suspended instance has no
#   sshd to answer, so the call fails opaquely (warm it first: `agentq prewarm -Ws <ws>`).
#
# WHAT THIS WRAPPER FIXES
#   1. BOUNDED: the child runs with a hard -TimeoutSec (default 90); on expiry ONLY this wrapper's own
#      child tree is killed and the exit code is 124 with a one-line reason. A wedged gcloud can no
#      longer hang an agent turn (the trap: gcloud serializes on its credential store under load and
#      can sit 10+ min looking like a wedge).
#   2. NON-INTERACTIVE: it pins --tunnel-through-iap --quiet and ssh flags chosen for the ACTUAL
#      backend. plink gets `-batch`; an OpenSSH backend gets
#      -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10
#      -o ServerAliveInterval=15 -o ServerAliveCountMax=3. The wrapper starts with the mode the local
#      SDK suggests and retries ONCE with the other mode when the failure names the backend mismatch
#      (`plink: unknown option` / an OpenSSH flag rejected as unknown), so it is correct on boxes
#      whose gcloud picks either backend without the caller knowing.
#   3. NO TERMINAL DEPENDENCY: the child is launched with [System.Diagnostics.Process] (no console
#      window, no shell), output is captured asynchronously (a killed child still yields its partial
#      output - E1 proved it), and the wrapper PRINTS the captured stdout/stderr itself. It never
#      relies on inheriting a terminal, so it behaves the same from an agent host, a scheduled task or
#      a remote session.
#   4. CONFIG-AWARE TARGET: -Ws <name> resolves project/zone from cloudRegistry
#      (agentq-config.json: $env:AGENTQ_CONFIG, then beside this script, then ..\bin, then
#      ~\.copilot\bin); -Instance -Zone -Project override everything. An unknown workspace is a
#      usage error (2) that names the known ones - never a guess.
#
# USAGE
#   pwsh -NoProfile -File ps/devcloud/dev-ssh.ps1 -Ws codai -Command 'uname -a; df -h / | tail -1'
#   pwsh -NoProfile -File ps/devcloud/dev-ssh.ps1 -Ws codai -- uname -a
#   pwsh -NoProfile -File ps/devcloud/dev-ssh.ps1 -Instance ws-agentq-win -Zone europe-west4-a `
#        -Project codai-training -Command 'echo hi' -TimeoutSec 30 -Json
#
# EXIT CODES: 0 ok | 124 timeout (own child killed) | 2 usage | otherwise the remote/gcloud exit code.
#
# NOTE ON ARGUMENT PARSING: deliberately NO param() block. Under `pwsh -File`, a param() block binds
# `--` to an empty parameter name ("parameter name '' is ambiguous" - measured 2026-12-17) and it
# binds bare command words POSITIONALLY ( `dev-ssh.ps1 uname -a` consumed 'uname' as -Ws ). Parsing
# $args by hand is what agentq.ps1 itself does and is the only form under which the documented
# `--` split and `-Command "<cmd with spaces and dashes>"` both behave.

$ErrorActionPreference = 'Stop'

function Usage([int]$Code, [string]$Msg) {
  if ($Msg) { [Console]::Error.WriteLine("dev-ssh: $Msg") }
  $w = if ($Code -eq 0) { [Console]::Out } else { [Console]::Error }
  $w.WriteLine('usage: dev-ssh.ps1 [-Ws <workspace>] [-Instance <vm>] [-Zone <zone>] [-Project <project>]')
  $w.WriteLine('                   [-Command "<remote cmd>"] [-TimeoutSec <n>] [-Json] [-GcloudPath <exe>]')
  $w.WriteLine('                   [-- <remote cmd...>]')
  $w.WriteLine('')
  $w.WriteLine('-Ws <name>        workspace name (default codai); project/zone come from cloudRegistry')
  $w.WriteLine('-Instance <vm>    explicit VM name (default ws-<Ws>); overrides the registry lookup')
  $w.WriteLine('-Command <text>   the remote command; the same text may follow `--` instead')
  $w.WriteLine('-TimeoutSec <n>   hard bound for the whole call (default 90; on expiry only this')
  $w.WriteLine('                  wrapper''s own child tree is killed and the exit code is 124)')
  $w.WriteLine('-Json             print ONE json object: {ws, vm, zone, exit, sec, stdoutTail, stderrTail}')
  $w.WriteLine('-GcloudPath <exe> the gcloud to run (default: $env:AGENTQ_GCLOUD, else gcloud.cmd on PATH)')
  $w.WriteLine('')
  $w.WriteLine('exit: 0 ok | 124 timeout | 2 usage | otherwise the remote/gcloud exit code')
  exit $Code
}

# ---------------------------------------------------------------------------- parse $args by hand
$script:argv = @($args)
$Ws = 'codai'
$Instance = $null
$Zone = $null
$Project = $null
$Command = $null
$TimeoutSec = 90
$WantJson = $false
$GcloudPath = $null
$cmdWords = @()

$dd = [array]::IndexOf($script:argv, '--')
if ($dd -ge 0) {
  $cmdWords = @($script:argv | Select-Object -Skip ($dd + 1))
  $script:argv = @($script:argv | Select-Object -First $dd)
}
$script:i = 0
$script:cur = ''
function TakeValue([string]$inline) {
  # value from '-Flag=value' when given, else the next token (which MUST exist)
  if ($null -ne $inline -and $inline -ne '') { return $inline }
  if ($script:i + 1 -ge $script:argv.Count) { Usage 2 ("$script:cur needs a value") }
  $script:i++
  return "$($script:argv[$script:i])"
}
while ($script:i -lt $script:argv.Count) {
  $a = "$($script:argv[$script:i])"
  $inline = $null
  if ($a -match '^-([^=]+)=(.*)$') { $a = "-$($Matches[1])"; $inline = $Matches[2] }
  $script:cur = $a
  switch ($a.ToLowerInvariant()) {
    '-ws' { $Ws = TakeValue $inline }
    '-instance' { $Instance = TakeValue $inline }
    '-zone' { $Zone = TakeValue $inline }
    '-project' { $Project = TakeValue $inline }
    '-command' { $Command = TakeValue $inline }
    '-gcloudpath' { $GcloudPath = TakeValue $inline }
    '-timeoutsec' {
      $v = TakeValue $inline
      $n = 0
      if (-not [int]::TryParse($v, [ref]$n) -or $n -lt 1 -or $n -gt 3600) { Usage 2 "-TimeoutSec expects 1..3600 seconds (got '$v')" }
      $TimeoutSec = $n
    }
    '-json' { $WantJson = $true }
    '-h' { Usage 0 '' }
    '--help' { Usage 0 '' }
    '-help' { Usage 0 '' }
    '-?' { Usage 0 '' }
    default {
      if ($a -like '-*') { Usage 2 "unknown flag '$a' (put the remote command after -- or in -Command)" }
      $cmdWords += $a   # a bare word is part of the remote command (dashes inside need -- or -Command)
    }
  }
  $script:i++
}
if (-not $Command) { $Command = ($cmdWords -join ' ') }
if (-not "$Command".Trim()) { Usage 2 'no remote command given: use -Command "<cmd>" or `-- <cmd...>`' }

# ------------------------------------------------------------------- target: workspace -> project/zone
$vm = if ($Instance) { $Instance } else { "ws-$Ws" }
$registry = $null
function Get-ConfigPath {
  $c = @()
  if ($env:AGENTQ_CONFIG) { $c += $env:AGENTQ_CONFIG }
  $c += (Join-Path $PSScriptRoot 'agentq-config.json')                        # installed: beside this script
  $c += (Join-Path (Split-Path -Parent $PSScriptRoot) 'bin\agentq-config.json') # repo: ps\devcloud -> ps\bin
  if ($env:USERPROFILE) { $c += (Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json') }
  foreach ($p in $c) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return $null
}
if (-not $Instance) {
  $cfgPath1 = Get-ConfigPath
  $cfg = $null
  if ($cfgPath1) { try { $cfg = Get-Content -LiteralPath $cfgPath1 -Raw | ConvertFrom-Json } catch { $cfg = $null } }
  if ($cfg -and $cfg.PSObject.Properties['cloudRegistry'] -and $cfg.cloudRegistry.PSObject.Properties[$Ws]) {
    $registry = $cfg.cloudRegistry.$Ws
  }
  if (-not $registry) {
    $known = if ($cfg -and $cfg.PSObject.Properties['cloudRegistry']) { @($cfg.cloudRegistry.PSObject.Properties.Name) } else { @() }
    Usage 2 ("unknown workspace '$Ws' (known: " + $(if ($known.Count) { $known -join ', ' } else { 'none found - no agentq-config.json readable' }) + "); or pass -Instance -Zone -Project explicitly")
  }
  if (-not $Zone -and "$($registry.zone)") { $Zone = "$($registry.zone)" }
  if (-not $Project -and "$($registry.project)") { $Project = "$($registry.project)" }
}
if (-not $Zone) { $Zone = 'europe-west4-a' }
if (-not $Project) { $Project = 'codai-training' }

# ---------------------------------------------------------------------------- resolve gcloud binary
$gc = $null
if ($GcloudPath) { $gc = $GcloudPath }
elseif ($env:AGENTQ_GCLOUD) { $gc = $env:AGENTQ_GCLOUD }
else {
  $c1 = Get-Command gcloud.cmd -ErrorAction SilentlyContinue
  if ($c1) { $gc = $c1.Source }
  else {
    $c2 = Get-Command gcloud -ErrorAction SilentlyContinue
    if ($c2) { $gc = $c2.Source }
  }
}
if (-not $gc) { Usage 2 'gcloud not found (no gcloud.cmd on PATH); pass -GcloudPath or set AGENTQ_GCLOUD' }
if (-not (Test-Path -LiteralPath $gc)) { Usage 2 "gcloud executable not found: $gc" }

# ------------------------------------------------------------------- ssh flag sets, one per backend
# MEASURED 2026-12-17: -o flags make the plink backend exit 1 in seconds ('unknown option "-o"'), while
# without ANY non-interactive flag plink runs the remote command and then never exits. The two sets are
# therefore not interchangeable, and the wrapper picks per attempt (see the retry rule below).
$opensshFlags = @(
  '--ssh-flag=-o BatchMode=yes'
  '--ssh-flag=-o StrictHostKeyChecking=accept-new'
  '--ssh-flag=-o ConnectTimeout=10'
  '--ssh-flag=-o ServerAliveInterval=15'
  '--ssh-flag=-o ServerAliveCountMax=3'
)
$puttyFlags = @('--ssh-flag=-batch')

# Which backend does gcloud on THIS box most likely pick? Signal 1: putty/plink discoverable on PATH
# (the documented trigger). Signal 2: the SDK's own bundled copy (bin\sdk\plink.exe) - E4 measured that
# gcloud uses it even when PATH is clean, so its presence counts as "plink likely".
$puttySignal = $false
foreach ($d in @("$env:PATH" -split ';')) {
  if (-not $d) { continue }
  foreach ($exe in @('putty.exe', 'plink.exe')) {
    try { if (Test-Path -LiteralPath (Join-Path $d $exe)) { $puttySignal = $true } } catch { }
  }
}
try {
  $sdkBin = Split-Path -Parent $gc
  if ($sdkBin -and (Test-Path -LiteralPath (Join-Path $sdkBin 'sdk\plink.exe'))) { $puttySignal = $true }
} catch { }

function Build-SshArgs([string[]]$flagSet) {
  $a = @(
    'compute', 'ssh', $vm,
    "--zone=$Zone", "--project=$Project",
    '--tunnel-through-iap', '--quiet',
    '--command', $Command
  )
  $a += $flagSet
  return $a
}

# --------------------------------------------------------------------------------------- run one try
function Invoke-Try([string[]]$sshArgs, [int]$CapSec) {
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch { }
  $pre = @()
  $exe = $gc
  if ($gc -match '\.ps1$') {
    # a .ps1 gcloud (or test seam) must be hosted by a PowerShell of ours
    $pw = (Get-Command pwsh -ErrorAction SilentlyContinue)
    $exe = if ($pw) { $pw.Source } else { 'pwsh.exe' }
    $pre = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $gc)
  }
  # ArgumentList (per-element, .NET Core) is the primary form: it quotes each argument correctly, which
  # is the whole ballgame for `--command "a; b -c"` (an array joined naively SPLITS at the spaces -
  # measured 2026-12-17, argument probe T2). Windows PowerShell 5.1 / .NET Framework lacks it and also
  # cannot start a .cmd without a shell, so the fallback builds ONE quoted line for cmd.exe /d /s /c
  # (the form measured to preserve arguments exactly, probe T4).
  $canArgList = $false
  try { $canArgList = ($null -ne $psi.ArgumentList) } catch { }
  if ($canArgList) {
    $psi.FileName = $exe
    foreach ($x in ($pre + $sshArgs)) { [void]$psi.ArgumentList.Add($x) }
  } else {
    $argsQuoted = @(($pre + $sshArgs) | ForEach-Object { '"' + ("$_" -replace '"', '\"') + '"' })
    if ($exe -match '\.(cmd|bat)$') {
      $psi.FileName = "$env:SystemRoot\System32\cmd.exe"
      $psi.Arguments = '/d /s /c ""' + $exe + '" ' + ($argsQuoted -join ' ') + '"'
    } else {
      $psi.FileName = $exe
      $psi.Arguments = $argsQuoted -join ' '
    }
  }

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = $null
  try { $p = [System.Diagnostics.Process]::Start($psi) }
  catch {
    return [pscustomobject]@{ Exit = 1; Sec = 0; Stdout = ''; Stderr = "could not start '$($psi.FileName)': $($_.Exception.Message)"; Killed = $false; StartFailed = $true }
  }
  # Drain both pipes ASYNCHRONOUSLY from the start: a child that fills a pipe buffer would otherwise
  # block forever while we wait on it (and a killed child still yields everything it wrote so far).
  $tOut = $p.StandardOutput.ReadToEndAsync()
  $tErr = $p.StandardError.ReadToEndAsync()
  $exited = $p.WaitForExit($CapSec * 1000)
  $killed = $false
  if (-not $exited) {
    $killed = $true
    # kill ONLY our own child tree (cmd/python/plink/IAP tunnel); never a foreign process
    try { $p.Kill($true) } catch { try { $p.Kill() } catch { } }
    [void]$p.WaitForExit(10000)
  }
  [void]$tOut.Wait(8000); [void]$tErr.Wait(8000)
  $o = ''; try { $o = $tOut.Result } catch { }
  $e = ''; try { $e = $tErr.Result } catch { }
  $code = if ($killed) { 124 } else { $p.ExitCode }
  return [pscustomobject]@{ Exit = $code; Sec = [int][Math]::Round($sw.Elapsed.TotalSeconds); Stdout = $o; Stderr = $e; Killed = $killed; StartFailed = $false }
}

# ------------------------------------------------------------------------------- run, with ONE retry
# The retry fires only on a FAST, BACKEND-NAMED failure (the other backend rejected the flags), never on
# a timeout (a slow remote is not a flag problem) and never on a genuine remote exit code.
$firstMode = if ($puttySignal) { 'putty' } else { 'openssh' }
function Flags-Of([string]$mode) { if ($mode -eq 'putty') { $puttyFlags } else { $opensshFlags } }
function Looks-BackendMismatch([string]$stderr) {
  # plink rejecting OpenSSH flags / anything rejecting plink's -batch; both are instant, pre-connection
  return ("$stderr" -match '(?i)plink:\s*unknown option') -or ("$stderr" -match '(?i)unknown option[^\r\n]*batch') -or ("$stderr" -match '(?i)(is not recognized as an internal or external command)')
}

$r = Invoke-Try (Build-SshArgs (Flags-Of $firstMode)) $TimeoutSec
$triedOther = $false
if (-not $r.Killed -and -not $r.StartFailed -and $r.Exit -ne 0 -and $r.Sec -lt [Math]::Max(30, [int]($TimeoutSec / 2)) -and (Looks-BackendMismatch $r.Stderr)) {
  $triedOther = $true
  $secondMode = if ($firstMode -eq 'putty') { 'openssh' } else { 'putty' }
  $remain = [Math]::Max(15, $TimeoutSec - $r.Sec)
  $r = Invoke-Try (Build-SshArgs (Flags-Of $secondMode)) $remain
}

# ------------------------------------------------------------------------------------- report + exit
$tail = { param([string]$s) if ($s.Length -gt 2000) { $s.Substring($s.Length - 2000) } else { $s } }
if ($WantJson) {
  [pscustomobject]@{
    ws = $Ws; vm = $vm; zone = $Zone; exit = $r.Exit; sec = $r.Sec
    stdoutTail = (& $tail $r.Stdout); stderrTail = (& $tail $r.Stderr)
  } | ConvertTo-Json -Compress -Depth 3 | Write-Output
}
else {
  if ($r.Stdout) { [Console]::Out.Write($r.Stdout) }
  if ($r.Stderr) { [Console]::Error.Write($r.Stderr) }
  if ($r.Killed) {
    [Console]::Error.WriteLine("dev-ssh: no answer from $vm within ${TimeoutSec}s - killed my own child tree (exit 124); if the workspace is idle it may be SUSPENDED - check: gcloud compute instances describe $vm --zone=$Zone --project=$Project ; warm it first: agentq prewarm -Ws $Ws")
  }
  elseif ($r.StartFailed) {
    [Console]::Error.WriteLine("dev-ssh: $($r.Stderr)")
  }
  elseif ($r.Exit -ne 0) {
    $modes = if ($triedOther) { " after a backend flag retry ($firstMode -> other)" } else { '' }
    [Console]::Error.WriteLine("dev-ssh: $vm exited $($r.Exit) after $($r.Sec)s$modes")
    if ("$($r.Stderr)" -match '(?i)host key') { [Console]::Error.WriteLine("dev-ssh: hint: the ssh backend has no cached host key for this VM (a recreated VM changes it); remove the stale entry for the tunnel host and retry") }
  }
}
exit $r.Exit
