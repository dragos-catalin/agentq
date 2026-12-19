# Suite for hooks\resident\axiom-daemon-ensure.ps1 (2026-12-19).
#
# That script exited 0 in silence when the AXIOM CLI was gone or node was missing, and it never checked that
# the daemon it started answered. The global package had become a junction into a pruned worktree, so the
# gate was dead for days with no trace anywhere. When /v1/health did not answer, it also killed whatever live
# process held the pid that daemon.json named, even an unrelated one that had reused a dead daemon's pid.
#
# Every case runs the REAL script as a child process in a sandbox. APPDATA and AXIOM_DAEMON_STATE point into
# a temp root, and the "CLI" is a small node HTTP server whose behaviour FAKE_AXIOM_MODE selects. Nothing
# outside the temp root is read or written. Every process the suite starts carries the temp root in its
# command line, and that is how cleanup finds them.
#   Run: pwsh -NoProfile -File test-axiom-daemon-ensure.ps1 [-Ensure <path>]
[CmdletBinding()]
param([string]$Ensure = '')
# Resolved in the BODY: Windows PowerShell 5.1 leaves $PSScriptRoot empty in a param default here.
if (-not $Ensure) { $Ensure = Join-Path $PSScriptRoot '..\hooks\resident\axiom-daemon-ensure.ps1' }
$Ensure = [IO.Path]::GetFullPath($Ensure)
$ErrorActionPreference = 'Continue'
$script:pass = 0; $script:fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
  if ($Ok) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name  $Detail" }
}
if (-not (Test-Path -LiteralPath $Ensure)) { Write-Host "FAIL: no ensure script at $Ensure"; exit 1 }
$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) { Write-Host 'FAIL: node is not on PATH, and the fake daemon is a node script'; exit 1 }
$shell = (Get-Process -Id $PID).Path
$root = Join-Path ([IO.Path]::GetTempPath()) "aq-axiom-ensure-$PID"

$fakeCli = @'
const http = require('http'), fs = require('fs');
const mode = process.env.FAKE_AXIOM_MODE || 'ok';
if (mode === 'die') process.exit(7);
const version = process.env.FAKE_AXIOM_VERSION || '9.9.9';
const srv = http.createServer((q, r) => {
  r.setHeader('content-type', 'application/json');
  r.end(JSON.stringify({ pid: process.pid, version }));
});
srv.listen(0, '127.0.0.1', () => {
  if (mode === 'mute') return;
  fs.writeFileSync(process.env.AXIOM_DAEMON_STATE, JSON.stringify({ pid: process.pid, port: srv.address().port, protocol: 2 }));
});
setTimeout(() => process.exit(0), 120000);
'@

function New-Box([string]$Name, [switch]$NoPackage) {
  $b = Join-Path $root $Name
  [void][IO.Directory]::CreateDirectory((Join-Path $b 'axiom'))
  $pkg = Join-Path $b 'appdata\npm\node_modules\@codai\axiom-mcp'
  if ($NoPackage) { [void][IO.Directory]::CreateDirectory((Split-Path $pkg)); return $b }
  [void][IO.Directory]::CreateDirectory((Join-Path $pkg 'dist'))
  [IO.File]::WriteAllText((Join-Path $pkg 'dist\cli.js'), $fakeCli)
  [IO.File]::WriteAllText((Join-Path $pkg 'package.json'), '{"name":"@codai/axiom-mcp","version":"9.9.9"}')
  $b
}
function Use-Env([hashtable]$Vars, [scriptblock]$Body) {
  $saved = @{}; foreach ($k in $Vars.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
  try { foreach ($k in $Vars.Keys) { [Environment]::SetEnvironmentVariable($k, $Vars[$k]) }; & $Body }
  finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
}
function Read-State([string]$Box) { try { [IO.File]::ReadAllText((Join-Path $Box 'axiom\daemon.json')) | ConvertFrom-Json } catch { $null } }
function Get-Health($St) { if (-not $St) { return $null }; try { Invoke-RestMethod -TimeoutSec 3 "http://127.0.0.1:$([int]$St.port)/v1/health" } catch { $null } }
function Test-Alive([int]$Id) { [bool](Get-Process -Id $Id -ErrorAction SilentlyContinue) }
function Read-Mark([string]$Box) { $m = Join-Path $Box 'axiom\daemon-ensure.err'; if (Test-Path -LiteralPath $m) { [IO.File]::ReadAllText($m) } else { '' } }
function Get-FreePort { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $p = $l.LocalEndpoint.Port; $l.Stop(); $p }

function Invoke-Ensure([string]$Box, [hashtable]$Vars = @{}, [switch]$NoNode) {
  $v = @{ APPDATA = (Join-Path $Box 'appdata'); AXIOM_DAEMON_STATE = (Join-Path $Box 'axiom\daemon.json'); AXIOM_DAEMON_ENSURE_WAIT_SEC = '10'; FAKE_AXIOM_MODE = $null; FAKE_AXIOM_VERSION = $null }
  foreach ($k in $Vars.Keys) { $v[$k] = $Vars[$k] }
  if ($NoNode) {
    $keep = foreach ($d in @($env:PATH -split ';')) {
      if (-not $d) { continue }
      $hit = $false
      foreach ($n in 'node.exe', 'node.cmd', 'node.bat', 'node.ps1') { if (Test-Path -LiteralPath (Join-Path $d $n)) { $hit = $true } }
      if (-not $hit) { $d }
    }
    $v['PATH'] = @($keep) -join ';'
  }
  Use-Env $v {
    $err = Join-Path $Box 'ensure.err'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Ensure`"") -NoNewWindow -PassThru `
      -RedirectStandardOutput (Join-Path $Box 'ensure.out') -RedirectStandardError $err
    $null = $p.Handle   # keeps ExitCode readable after the process is gone
    if (-not $p.WaitForExit(60000)) { try { $p.Kill() } catch { } }
    $p.WaitForExit()
    [pscustomobject]@{ Code = $p.ExitCode; Ms = $sw.ElapsedMilliseconds; Err = "$(Get-Content -Raw -LiteralPath $err -ErrorAction SilentlyContinue)"; State = (Read-State $Box); Mark = (Read-Mark $Box) }
  }
}
function Start-Fake([string]$Box, [hashtable]$Vars = @{}, [string[]]$Extra = @()) {
  $v = @{ AXIOM_DAEMON_STATE = (Join-Path $Box 'axiom\daemon.json') }
  foreach ($k in $Vars.Keys) { $v[$k] = $Vars[$k] }
  Use-Env $v {
    $cli = Join-Path $Box 'appdata\npm\node_modules\@codai\axiom-mcp\dist\cli.js'
    $p = Start-Process -FilePath $node -ArgumentList (@("`"$cli`"") + $Extra) -NoNewWindow -PassThru
    if (-not $Vars.ContainsKey('FAKE_AXIOM_MODE')) {
      for ($i = 0; $i -lt 50; $i++) { Start-Sleep -Milliseconds 200; $st = Read-State $Box; if ($st -and $st.pid -eq $p.Id) { break } }
    } else { Start-Sleep -Milliseconds 800 }
    $p
  }
}

try {
  # A. no package at all
  $b = New-Box 'a-none' -NoPackage
  $r = Invoke-Ensure $b
  Check 'A no CLI: exit 3 (it used to be a silent 0)' ($r.Code -eq 3) "code=$($r.Code) err=$($r.Err)"
  Check 'A no CLI: one line beside daemon.json says why' ($r.Mark -match 'exit=3 .*not installed') "mark=$($r.Mark)"
  Check 'A no CLI: and stderr says it too' ($r.Err -match 'not installed') "err=$($r.Err)"

  # B. the 2026-12-19 incident: the global package is a junction whose target was pruned
  $b = New-Box 'b-junction' -NoPackage
  $gone = Join-Path $b 'pruned-slot'
  [void][IO.Directory]::CreateDirectory((Join-Path $gone 'dist'))
  $pkgB = Join-Path $b 'appdata\npm\node_modules\@codai\axiom-mcp'
  New-Item -ItemType Junction -Path $pkgB -Target $gone | Out-Null
  [IO.Directory]::Delete($gone, $true)
  $r = Invoke-Ensure $b
  Check 'B dangling junction: exit 3' ($r.Code -eq 3) "code=$($r.Code) err=$($r.Err)"
  Check 'B dangling junction: the reason names the link and its gone target' ($r.Mark -match 'is a link to' -and $r.Mark -match 'pruned-slot') "mark=$($r.Mark)"
  [IO.Directory]::Delete($pkgB, $false)

  # C. node missing from PATH
  $b = New-Box 'c-nonode'
  $r = Invoke-Ensure $b -NoNode
  Check 'C no node: exit 4 (it used to be a silent 0)' ($r.Code -eq 4) "code=$($r.Code) err=$($r.Err)"
  Check 'C no node: the reason is written' ($r.Mark -match 'exit=4 .*node') "mark=$($r.Mark)"

  # D. a fresh start answers, and a success clears an old failure line
  $b = New-Box 'd-start'
  [IO.File]::WriteAllText((Join-Path $b 'axiom\daemon-ensure.err'), "old failure`n")
  $r = Invoke-Ensure $b
  $h = Get-Health $r.State
  Check 'D start: exit 0' ($r.Code -eq 0) "code=$($r.Code) err=$($r.Err)"
  Check 'D start: daemon.json names a pid that answers /v1/health as itself' ($h -and $r.State -and $h.pid -eq $r.State.pid -and $h.version -eq '9.9.9') "state=$($r.State | ConvertTo-Json -Compress) health=$($h | ConvertTo-Json -Compress)"
  Check 'D start: the old failure line is gone' (-not $r.Mark) "mark=$($r.Mark)"

  # E. idempotent: a healthy daemon is left alone
  $pid1 = if ($r.State) { [int]$r.State.pid } else { 0 }
  $r = Invoke-Ensure $b
  Check 'E healthy: a second run exits 0 and keeps the same daemon' ($r.Code -eq 0 -and $pid1 -and $r.State.pid -eq $pid1 -and (Test-Alive $pid1)) "code=$($r.Code) pid1=$pid1 now=$($r.State.pid)"

  # F. upgrade: a daemon answering an older version is replaced
  $b = New-Box 'f-upgrade'
  $old = Start-Fake $b @{ FAKE_AXIOM_VERSION = '9.9.8' }
  $r = Invoke-Ensure $b
  $h = Get-Health $r.State
  Check 'F upgrade: exit 0' ($r.Code -eq 0) "code=$($r.Code) err=$($r.Err)"
  Check 'F upgrade: the daemon that answered with the old version is stopped' (-not (Test-Alive $old.Id)) "old=$($old.Id)"
  Check 'F upgrade: a new daemon answers with the installed version' ($h -and $h.version -eq '9.9.9' -and $h.pid -ne $old.Id) "health=$($h | ConvertTo-Json -Compress)"

  # G. recycled pid: daemon.json names a live process that is NOT the daemon
  $b = New-Box 'g-recycled'
  $bystander = Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-Command', "Start-Sleep -Seconds 120; '$root'") -NoNewWindow -PassThru
  [IO.File]::WriteAllText((Join-Path $b 'axiom\daemon.json'), "{`"pid`":$($bystander.Id),`"port`":$(Get-FreePort),`"protocol`":2}")
  $r = Invoke-Ensure $b
  Check 'G recycled pid: the unrelated process is NOT killed' (Test-Alive $bystander.Id) "pid=$($bystander.Id)"
  Check 'G recycled pid: a daemon is started anyway, exit 0' ($r.Code -eq 0 -and $r.State -and $r.State.pid -ne $bystander.Id) "code=$($r.Code) err=$($r.Err)"

  # H. hung daemon: node running `serve --hook` that never answers is replaced
  $b = New-Box 'h-hung'
  $hung = Start-Fake $b @{ FAKE_AXIOM_MODE = 'mute' } @('serve', '--hook')
  [IO.File]::WriteAllText((Join-Path $b 'axiom\daemon.json'), "{`"pid`":$($hung.Id),`"port`":$(Get-FreePort),`"protocol`":2}")
  $r = Invoke-Ensure $b
  Check 'H hung daemon: it is stopped' (-not (Test-Alive $hung.Id)) "pid=$($hung.Id)"
  Check 'H hung daemon: a new one answers, exit 0' ($r.Code -eq 0 -and (Get-Health $r.State)) "code=$($r.Code) err=$($r.Err)"

  # I. the started daemon exits at once
  $b = New-Box 'i-dies'
  $r = Invoke-Ensure $b @{ FAKE_AXIOM_MODE = 'die' }
  Check 'I daemon exits at once: exit 5, the reason says it exited' ($r.Code -eq 5 -and $r.Mark -match 'exit=5 .*exited') "code=$($r.Code) mark=$($r.Mark)"
  Check 'I daemon exits at once: reported without sitting out the wait' ($r.Ms -lt 8000) "ms=$($r.Ms)"

  # J. the started daemon never answers
  $b = New-Box 'j-mute'
  $r = Invoke-Ensure $b @{ FAKE_AXIOM_MODE = 'mute'; AXIOM_DAEMON_ENSURE_WAIT_SEC = '2' }
  Check 'J daemon never answers: exit 5 after the wait' ($r.Code -eq 5 -and $r.Mark -match 'did not answer') "code=$($r.Code) mark=$($r.Mark)"
} finally {
  Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { "$($_.CommandLine)".IndexOf($root, [StringComparison]::OrdinalIgnoreCase) -ge 0 } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 300
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "PASS $script:pass   FAIL $script:fail"
exit $(if ($script:fail) { 1 } else { 0 })
