# Keeps the AXIOM gate daemon (axiom serve --hook) alive so hook-pre.ps1's native client
# (~\.axiom\bin\axiom-hook.exe) answers in ~100 ms instead of a node cold start per tool call.
# Idempotent: exits when ~\.axiom\daemon.json names a live process that answers /v1/health with the
# installed axiom version. Run by the scheduled task 'axiom-daemon' (logon + every 10 min).
$ErrorActionPreference = 'SilentlyContinue'
$cli = Join-Path $env:APPDATA 'npm\node_modules\@codai\axiom-mcp\dist\cli.js'
if (-not (Test-Path -LiteralPath $cli)) { exit 0 }
$want = ''
try { $want = (Get-Content -Raw (Join-Path (Split-Path (Split-Path $cli)) 'package.json') | ConvertFrom-Json).version } catch { }
$state = Join-Path $HOME '.axiom\daemon.json'
if (Test-Path -LiteralPath $state) {
  try {
    $s = Get-Content -Raw $state | ConvertFrom-Json
    if (Get-Process -Id $s.pid) {
      $h = Invoke-RestMethod -TimeoutSec 3 "http://127.0.0.1:$($s.port)/v1/health"
      if ($h.pid -eq $s.pid -and (-not $want -or $h.version -eq $want)) { exit 0 }
      # Alive but stale (the global install was upgraded): replace it so the native client stops
      # getting 409 version mismatches and falling back to the slow path.
      Stop-Process -Id $s.pid -Force
      Start-Sleep -Milliseconds 500
    }
  } catch { }
}
$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) { exit 0 }
$log = Join-Path $HOME '.axiom\daemon.log'
Start-Process -FilePath $node -ArgumentList @("`"$cli`"", 'serve', '--hook', '--root', 'E:\gh') -WindowStyle Hidden `
  -RedirectStandardOutput $log -RedirectStandardError "$log.err" | Out-Null
