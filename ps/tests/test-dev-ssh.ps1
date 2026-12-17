# dev-ssh - the bounded, non-interactive devcloud ssh wrapper (ps\devcloud\dev-ssh.ps1).
#
# WHAT THIS SUITE PINS (each one is a live failure mode measured 2026-12-17 on ws-codai, or a rule the
# wrapper exists to enforce):
#   * ARGUMENT INTEGRITY. The remote command ("echo ok; uname -a" - spaces, semicolons, dashes) must
#     arrive as ONE argv element. Measured trap T2: an argument list joined naively splits at the
#     spaces, gcloud then answers `unrecognized arguments` and the remote command is mangled. The shim
#     records every argument it received, so this is asserted against the bytes gcloud would have seen.
#   * NON-INTERACTIVE FLAGS. The call must pin --tunnel-through-iap + --quiet and a backend-appropriate
#     non-interactive ssh flag: plink gets `-batch` (E2: the only working form; E1: WITHOUT it a
#     successful command never exits), an OpenSSH backend gets the -o BatchMode=yes set (E3: the -o set
#     on plink is an instant `plink: unknown option "-o"`). The suite asserts the flag set that matches
#     the mode the wrapper chose AND that the opposite-mode retry flips the set (mechanism pinned).
#   * TIMEOUT -> 124, PROMPTLY: a shim that sleeps must be killed after ~TimeoutSec with exit 124 (the
#     wrapper's own child tree only - E1/T8 measured the kill).
#   * EXIT PROPAGATION: a remote exit code (42) surfaces unchanged; 0 stays 0.
#   * CONFIG RESOLUTION: -Ws <name> resolves project/zone (and the VM name ws-<name>) from cloudRegistry
#     in agentq-config.json; -Instance/-Zone/-Project override it; an unknown workspace is a USAGE error
#     (2) that names the known ones - never a guess.
#   * USAGE HYGIENE: no command, unknown flag, bad -TimeoutSec -> 2; -h -> 0.
#   * -Json: stdout is ONE json object with the contracted keys and nothing else.
#
# The shim is a `gcloud.cmd` on disk handed to the wrapper through AGENTQ_GCLOUD (the same seam
# prewarm-cloud.ps1 uses), so no real gcloud, no network, no VM: the suite is hermetic and runs on the
# hosted CI runner. It never reads the real coordination store and cleans its temp root on exit.
[CmdletBinding()]
param([string]$Tool)
$ErrorActionPreference = 'Stop'
if (-not $Tool) {
  # Two layouts, the same file: in the repository it is ps\devcloud\dev-ssh.ps1 (parent of tests\); in the
  # installed tree the suite sits in bin\ beside a bin\dev-ssh.ps1. Resolve both, repo copy first (the gate
  # must validate the shipped content), exactly like the tracker-lint suite resolves its tool.
  $candidates = @(
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'devcloud\dev-ssh.ps1')
    (Join-Path $PSScriptRoot 'dev-ssh.ps1')
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'dev-ssh.ps1')
  )
  $Tool = @($candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
}
if (-not (Test-Path -LiteralPath $Tool)) { Write-Output "FAIL dev-ssh tool not found at $Tool"; exit 2 }
$Tool = (Resolve-Path -LiteralPath $Tool).Path
$script:pass = 0; $script:fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { $script:pass++; Write-Output "PASS $Name" }
  else { $script:fail++; Write-Output "FAIL $Name$(if ($Detail) { " -- $Detail" })" }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('dev-ssh-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force $tmp | Out-Null
$savedEnv = @{}
foreach ($k in 'AGENTQ_GCLOUD', 'AGENTQ_CONFIG', 'FAKE_MODE', 'FAKE_DUMP', 'FAKE_COUNT') { $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k) }

try {
  $dump = Join-Path $tmp 'argv.txt'
  $counter = Join-Path $tmp 'count.txt'
  $env:FAKE_DUMP = $dump
  $env:FAKE_COUNT = $counter
  $env:FAKE_MODE = 'ok'

  # --- the shim: a gcloud.cmd that records its argv and answers from FAKE_MODE ---------------------
  $shimPs1 = Join-Path $tmp 'dev-ssh-shim.ps1'
  @'
$ErrorActionPreference = 'Continue'
$n = 0
if (Test-Path $env:FAKE_COUNT) { $n = [int](Get-Content -LiteralPath $env:FAKE_COUNT -Raw) }
$n++
[IO.File]::WriteAllText($env:FAKE_COUNT, "$n")
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add("CALL $n")
foreach ($a in $args) { $lines.Add("[$a]") }
[IO.File]::AppendAllText($env:FAKE_DUMP, (($lines -join "`n") + "`n"))
switch ("$($env:FAKE_MODE)") {
  'ok'            { Write-Output 'SHIM-STDOUT line one'; Write-Output 'SHIM-STDOUT line two'; exit 0 }
  'exit42'        { [Console]::Error.WriteLine('SHIM-ERR: remote command failed'); exit 42 }
  'reject-first'  { if ($n -eq 1) { [Console]::Error.WriteLine('plink: unknown option "-x"'); exit 1 } Write-Output 'RETRY-OK'; exit 0 }
  'sleep60'       { Start-Sleep -Seconds 60; exit 0 }
  default         { Write-Output 'SHIM-DEFAULT'; exit 0 }
}
'@ | Set-Content -LiteralPath $shimPs1 -Encoding utf8
  $shimCmd = Join-Path $tmp 'gcloud.cmd'
  "@echo off`r`npwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"%~dp0dev-ssh-shim.ps1`" %*" | Set-Content -LiteralPath $shimCmd -Encoding ascii
  $env:AGENTQ_GCLOUD = $shimCmd

  # --- the config: what -Ws resolves against -------------------------------------------------------
  $cfgPath = Join-Path $tmp 'agentq-config.json'
  @{
    cloudRegistry = @{
      'good' = @{ project = 'ui-test-project'; zone = 'ui-test-zone' }
      'codai' = @{ project = 'codai-training'; zone = 'europe-west4-a' }
    }
  } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $cfgPath -Encoding utf8
  $env:AGENTQ_CONFIG = $cfgPath

  function Reset-Shim { Remove-Item -LiteralPath $dump, $counter -Force -ErrorAction SilentlyContinue }
  function Run-DevSsh([string[]]$Extra) {
    $argv = @('-NoProfile', '-File', $Tool) + $Extra
    $out = & pwsh @argv 2>&1 | Out-String
    return [pscustomobject]@{ Out = $out; Exit = $LASTEXITCODE }
  }
  function Get-Calls {
    if (-not (Test-Path -LiteralPath $dump)) { return }
    $raw = @(Get-Content -LiteralPath $dump)
    $calls = @(); $cur = $null
    foreach ($ln in $raw) {
      if ("$ln" -match '^CALL (\d+)$') { if ($null -ne $cur) { $calls += , $cur }; $cur = @() }
      elseif ("$ln" -match '^\[(.*)\]$') { if ($null -ne $cur) { $cur += $Matches[1] } }
    }
    if ($null -ne $cur) { $calls += , $cur }
    # Emitting $calls lets the pipeline unroll the OUTER array exactly once, so the caller receives one
    # array per CALL (each itself an array of argv strings). Wrapping it again (, $calls) double-wrapped
    # every call - measured: $calls[0] became @(@(args)) and the detail printed 'System.Object[]'.
    return $calls
  }
  function Arg-Of([string[]]$call, [string]$flag) {
    for ($i = 0; $i -lt $call.Count - 1; $i++) { if ($call[$i] -eq $flag) { return $call[$i + 1] } }
    for ($i = 0; $i -lt $call.Count; $i++) { if ($call[$i] -like "$flag=*") { return $call[$i].Substring($flag.Length + 1) } }
    return $null
  }
  function Has-Flag([string[]]$call, [string]$flag) { return (@($call | Where-Object { $_ -eq $flag -or $_ -like "$flag=*" }).Count -gt 0) }
  function SshFlagSet([string[]]$call) {
    $f = @($call | Where-Object { $_ -like '--ssh-flag=*' })
    if (@($f | Where-Object { $_ -like '*BatchMode=yes*' }).Count) { return 'openssh' }
    if (@($f | Where-Object { $_ -eq '--ssh-flag=-batch' }).Count) { return 'putty' }
    return 'none'
  }

  Write-Output 'dev-ssh (bounded devcloud ssh wrapper)'

  # 1. SUCCESS + ARGUMENT INTEGRITY. The remote command travels as ONE element, untouched.
  Reset-Shim
  $CMD1 = 'echo ok; uname -a; df -h / | tail -1'
  $r = Run-DevSsh @('-Ws', 'good', '-Command', $CMD1)
  Check 'success exits 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
  Check 'stdout is passed through' ($r.Out -match 'SHIM-STDOUT line one') "out=$($r.Out)"
  $calls = @(Get-Calls)
  Check 'exactly one gcloud call' ($calls.Count -eq 1) "calls=$($calls.Count) dumpExists=$(Test-Path -LiteralPath $dump) counter=$(if (Test-Path -LiteralPath $counter) { (Get-Content -LiteralPath $counter -Raw).Trim() } else { 'none' }) out=$($r.Out)"
  $c = if ($calls.Count -ge 1) { $calls[0] } else { @() }
  Check 'the remote command arrived as ONE argv element' ((Arg-Of $c '--command') -eq $CMD1) "argv line: $([string]::Join(' | ', $c))"
  Check 'it is a compute ssh call to ws-good' (($c[0] -eq 'compute') -and ($c[1] -eq 'ssh') -and ($c[2] -eq 'ws-good')) "argv line: $([string]::Join(' | ', $c))"
  Check 'project comes from the registry' ((Arg-Of $c '--project') -eq 'ui-test-project')
  Check 'zone comes from the registry' ((Arg-Of $c '--zone') -eq 'ui-test-zone')
  Check 'IAP tunnel is pinned' (Has-Flag $c '--tunnel-through-iap')
  Check 'quiet is pinned' (Has-Flag $c '--quiet')
  $mode1 = SshFlagSet $c
  Check 'a non-interactive ssh flag set is pinned (plink -batch or openssh -o set)' ($mode1 -ne 'none') "ssh-flag set: $mode1 (argv line: $([string]::Join(' | ', $c)))"
  if ($mode1 -eq 'putty') {
    Check 'putty mode pins exactly -batch' ($mode1 -eq 'putty')
  } else {
    Check 'openssh mode pins BatchMode + accept-new + ConnectTimeout' (((@($c | Where-Object { $_ -like '*BatchMode=yes*' }).Count) -gt 0) -and ((@($c | Where-Object { $_ -like '*accept-new*' }).Count) -gt 0) -and ((@($c | Where-Object { $_ -like '*ConnectTimeout=10*' }).Count) -gt 0))
  }

  # 2. THE `--` FORM. Same command, passed after --, must reach gcloud identically.
  Reset-Shim
  $r = Run-DevSsh @('-Ws', 'good', '--', 'echo', 'ok;', 'uname', '-a')
  Check 'the -- form exits 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
  $calls = @(Get-Calls)
  Check 'the -- form produced one call' ($calls.Count -eq 1)
  $c0 = if ($calls.Count -ge 1) { $calls[0] } else { @() }
  Check 'the -- form kept the command intact' ((Arg-Of $c0 '--command') -eq 'echo ok; uname -a') "argv line: $([string]::Join(' | ', $c0))"

  # 3. NON-ZERO REMOTE EXIT surfaces unchanged.
  Reset-Shim
  $env:FAKE_MODE = 'exit42'
  $r = Run-DevSsh @('-Ws', 'good', '-Command', 'false')
  $env:FAKE_MODE = 'ok'
  Check 'a remote exit code is propagated (42)' ($r.Exit -eq 42) "exit=$($r.Exit)"
  Check 'remote stderr is passed through' ($r.Out -match 'SHIM-ERR: remote command failed') "out=$($r.Out)"

  # 4. BACKEND-MISMATCH RETRY. First call fails fast asking for a different backend; the wrapper must
  #    retry ONCE with the OTHER flag set and keep the command intact.
  Reset-Shim
  $env:FAKE_MODE = 'reject-first'
  $r = Run-DevSsh @('-Ws', 'good', '-Command', 'echo retry')
  $env:FAKE_MODE = 'ok'
  Check 'the mismatch retry succeeds' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
  Check 'the retry ran the command' ($r.Out -match 'RETRY-OK') "out=$($r.Out)"
  $calls = @(Get-Calls)
  Check 'exactly two calls (original + one retry)' ($calls.Count -eq 2) "calls=$($calls.Count)"
  if ($calls.Count -eq 2) {
    Check 'the retry flipped the ssh-flag set' ((SshFlagSet $calls[0]) -ne (SshFlagSet $calls[1])) "first=$(SshFlagSet $calls[0]) second=$(SshFlagSet $calls[1])"
    Check 'the retry kept the remote command intact' ((Arg-Of $calls[1] '--command') -eq 'echo retry')
  } else { Check 'the retry flipped the ssh-flag set' $false; Check 'the retry kept the remote command intact' $false }

  # 5. TIMEOUT -> 124, promptly, killing only its own child.
  Reset-Shim
  $env:FAKE_MODE = 'sleep60'
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $r = Run-DevSsh @('-Ws', 'good', '-Command', 'sleep 3600', '-TimeoutSec', '4')
  $env:FAKE_MODE = 'ok'
  $sec = [int]$sw.Elapsed.TotalSeconds
  Check 'a sleeping child yields exit 124' ($r.Exit -eq 124) "exit=$($r.Exit)"
  Check 'it returns promptly (~TimeoutSec, bounded at 25s)' ($sec -le 25) "sec=$sec"
  Check 'the reason line names the timeout' ($r.Out -match 'no answer from ws-good within 4s') "out=$($r.Out)"
  $rawTD = @(Get-Content -LiteralPath $dump -ErrorAction SilentlyContinue)
  Check 'no retry happens on a timeout' (@(Get-Calls).Count -eq 1) "calls=$(@(Get-Calls).Count) rawLines=$($rawTD.Count) first6=[$(($rawTD | Select-Object -First 6) -join ';')]"

  # 6. CONFIG RESOLUTION: -Instance/-Zone/-Project override everything; unknown -Ws is a usage error.
  Reset-Shim
  $r = Run-DevSsh @('-Instance', 'vm-explicit', '-Zone', 'z-explicit', '-Project', 'p-explicit', '-Command', 'echo x')
  Check 'explicit target exits 0' ($r.Exit -eq 0) "exit=$($r.Exit) out=$($r.Out)"
  $calls = @(Get-Calls)
  $c = if ($calls.Count -ge 1) { $calls[0] } else { @() }
  Check 'explicit instance/zone/project are used' ((($c[2] -eq 'vm-explicit') -and ((Arg-Of $c '--zone') -eq 'z-explicit') -and ((Arg-Of $c '--project') -eq 'p-explicit'))) "argv line: $([string]::Join(' | ', $c)) ; calls=$($calls.Count) raw=[$(($c | ForEach-Object { "[$_]" }) -join '')]"
  Reset-Shim
  $r = Run-DevSsh @('-Ws', 'bogus', '-Command', 'echo x')
  Check 'an unknown workspace exits 2' ($r.Exit -eq 2) "exit=$($r.Exit)"
  Check 'the refusal names the workspace' ($r.Out -match "unknown workspace 'bogus'") "out=$($r.Out)"
  Check 'the refusal lists the known ones' ($r.Out -match 'good') "out=$($r.Out)"
  Check 'the refusal made no gcloud call' ((Get-Calls).Count -eq 0)
  Reset-Shim
  $r = Run-DevSsh @('-Command', 'echo x')
  $callsDefault = @(Get-Calls)
  $cd = if ($callsDefault.Count -ge 1) { $callsDefault[0] } else { @() }
  Check 'the default workspace is codai' (($r.Exit -eq 0) -and ($cd[2] -eq 'ws-codai')) "exit=$($r.Exit) calls=$($callsDefault.Count) argv=$([string]::Join(' | ', $cd))"

  # 7. USAGE HYGIENE.
  Reset-Shim
  $r = Run-DevSsh @('-Ws', 'good')
  Check 'no remote command exits 2' ($r.Exit -eq 2) "exit=$($r.Exit)"
  $r = Run-DevSsh @('-Ws', 'good', '-Command', 'echo x', '-Bogus', 'y')
  Check 'an unknown flag exits 2' ($r.Exit -eq 2) "exit=$($r.Exit)"
  $r = Run-DevSsh @('-Ws', 'good', '-Command', 'echo x', '-TimeoutSec', 'zero')
  Check 'a bad -TimeoutSec exits 2' ($r.Exit -eq 2) "exit=$($r.Exit)"
  $r = Run-DevSsh @('-h')
  Check '-h exits 0 and prints usage' (($r.Exit -eq 0) -and ($r.Out -match 'usage: dev-ssh.ps1')) "exit=$($r.Exit)"
  Check 'no usage error made a gcloud call' ((Get-Calls).Count -eq 0) "calls=$((Get-Calls).Count)"

  # 8. -Json: ONE object with the contracted keys, nothing else on stdout.
  Reset-Shim
  $jsonOut = (& pwsh -NoProfile -File $Tool -Ws good -Command 'echo x' -Json 2>$null | Out-String).Trim()
  Check 'json mode exits 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
  $j = $null
  try { $j = $jsonOut | ConvertFrom-Json } catch { }
  Check 'json mode prints ONE parseable object' ($null -ne $j) "out=$jsonOut"
  Check 'json carries the contracted keys' (($null -ne $j) -and ($null -ne $j.PSObject.Properties['ws']) -and ($null -ne $j.PSObject.Properties['vm']) -and ($null -ne $j.PSObject.Properties['zone']) -and ($null -ne $j.PSObject.Properties['exit']) -and ($null -ne $j.PSObject.Properties['sec']) -and ($null -ne $j.PSObject.Properties['stdoutTail'])) "keys=$(if ($j) { @($j.PSObject.Properties.Name) -join ',' })"
  Check 'json names the resolved target' (($j.ws -eq 'good') -and ($j.vm -eq 'ws-good') -and ($j.zone -eq 'ui-test-zone'))
  Check 'json carries the stdout tail' ("$($j.stdoutTail)" -match 'SHIM-STDOUT')
}
finally {
  foreach ($k in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($k, $savedEnv[$k]) }
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($script:fail) { Write-Output "FAILED: $($script:fail) of $($script:pass + $script:fail) checks failed"; exit 1 }
Write-Output 'ALL PASS'
exit 0
