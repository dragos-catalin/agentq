# Keeps the console-flash catcher running: scheduled task entry point (every 15 min).
# If a catcher process is already alive, exits at once; otherwise starts it hidden.
# Deliberately launched by the task through wscript + hidden-run.vbs so the task itself never flashes.
$ErrorActionPreference = 'Continue'
$catcher = Join-Path $PSScriptRoot 'console-flash-catcher.ps1'
$log = Join-Path $PSScriptRoot 'console-flash-ensure.log'
$hb = Join-Path $PSScriptRoot 'console-flash-catcher.hb'

function Say([string]$m) {
    try { Add-Content -LiteralPath $log -Value ((Get-Date -Format o) + ' ' + $m) -ErrorAction Stop } catch { }
}

# already running? match the script path in any pwsh/powershell command line
try {
    # Freshness of the catcher's heartbeat is the liveness test: a process-line scan cannot tell the
    # catcher from its own ensure/job wrappers, whose command lines contain the same path.
    if (Test-Path $hb) {
        $age = ((Get-Date) - (Get-Item $hb).LastWriteTime).TotalSeconds
        $hbPid = ((Get-Content $hb -Raw -EA 0).Trim())
        if ($age -lt 180) {
            # Fresh heartbeat is not enough: a crashed process leaves the file fresh for a while.
            # The pid it wrote is the cheap second witness (Get-Process costs ~1 ms here).
            $alivePid = $false
            if ($hbPid -match '^\d+$') { $alivePid = [bool](Get-Process -Id ([int]$hbPid) -ErrorAction SilentlyContinue) }
            if ($alivePid) { Say ('alive (heartbeat ' + [int]$age + 's) pid=' + $hbPid); exit 0 }
            Say ('heartbeat ' + [int]$age + 's but pid ' + $hbPid + ' is gone - restarting')
        } else {
            Say ('stale heartbeat ' + [int]$age + 's - restarting')
        }
    } else { Say 'no heartbeat - starting' }

    if (-not (Test-Path $catcher)) { Say 'catcher script missing'; exit 2 }

    # ShellExecute + Hidden: its own hidden console, no inherited handles.
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = (Get-Command pwsh -ErrorAction Stop).Source
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $catcher + '"'
    $psi.UseShellExecute = $true
    $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $psi.WorkingDirectory = $PSScriptRoot
    $p = [Diagnostics.Process]::Start($psi)
    Say ('started pid=' + $p.Id)
    exit 0
} catch {
    Say ('ERROR ' + $_.Exception.Message)
    exit 3
}
