# Spawn broker (ADR 0016, wave 1 prototype): a long-lived HIDDEN-CONSOLE service that starts child
# processes so they INHERIT its console - windowless by construction, whatever flags the caller used.
# This is the 'reuse an active service' answer to the console-flash class for spawns that no flag can
# fix (ShellExecute from any parent creates a NEW console: measured repeatedly, 2026-12-16/17).
#
# Protocol: one JSON line request, one JSON line reply, on a named pipe (default codai-spawn).
#   request : {"exe":"pwsh","cmdline":"-NoProfile -c echo hi","cwd":"E:\\gh","wait":true}
#   reply   : {"ok":true,"pid":123,"exit":0}   |  {"ok":false,"error":"..."}
#   ping    : {"ping":true}                    -> {"ok":true,"pong":true}
#
# Contract proven by ps/tests/test-spawn-broker.ps1 with the catcher PAUSED (so a visible window can
# never be blamed on hiding): a raw Start-Process spawn from a console-less parent = a visible window;
# the same spawn THROUGH the broker = no window, and the exit code still reaches the caller.
#
# Start it hidden (same pattern as the catcher):
#   wscript.exe hidden-run.vbs --wait pwsh -NoProfile -File spawn-broker.ps1
[CmdletBinding()]
param(
    [string]$PipeName = 'codai-spawn',
    [int]$IdleExitMin = 0,
    [string]$LogPath = $null
)
$ErrorActionPreference = 'Continue'
if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot 'spawn-broker.log' }
function L([string]$m) {
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 8MB) { Move-Item $LogPath ($LogPath + '.1') -Force -ErrorAction SilentlyContinue }
        Add-Content -LiteralPath $LogPath -Value ((Get-Date -Format o) + ' ' + $m) -Encoding utf8 -ErrorAction Stop
    } catch { }
}

L ('start pid=' + $PID + ' pipe=' + $PipeName)
$served = 0
while ($true) {
    $server = $null
    try {
        $server = [IO.Pipes.NamedPipeServerStream]::new($PipeName, [IO.Pipes.PipeDirection]::InOut, 1, [IO.Pipes.PipeTransmissionMode]::Byte, [IO.Pipes.PipeOptions]::Asynchronous)
        $task = $server.WaitForConnectionAsync()
        $deadline = if ($IdleExitMin -gt 0) { (Get-Date).AddMinutes($IdleExitMin) } else { [DateTime]::MaxValue }
        while (-not $task.Wait(1000)) {
            if ((Get-Date) -gt $deadline) { L 'idle exit'; exit 0 }
        }
        $reader = [IO.StreamReader]::new($server)
        $writer = [IO.StreamWriter]::new($server)
        $writer.AutoFlush = $true
        $line = $reader.ReadLine()
        $req = $null
        try { $req = $line | ConvertFrom-Json } catch { }
        if (-not $req) { $writer.WriteLine('{"ok":false,"error":"bad request"}') }
        elseif ($req.PSObject.Properties['ping'] -and $req.ping) { $writer.WriteLine('{"ok":true,"pong":true}'); $served++ }
        else {
            $exe = "$($req.exe)"
            $cmdline = if ($req.PSObject.Properties['cmdline']) { "$($req.cmdline)" } else { '' }
            $cwd = if ($req.PSObject.Properties['cwd'] -and $req.cwd) { "$($req.cwd)" } else { $PSScriptRoot }
            $doWait = $true
            if ($req.PSObject.Properties['wait']) { $doWait = [bool]$req.wait }
            if (-not $exe) { $writer.WriteLine('{"ok":false,"error":"exe required"}') }
            else {
                $psi = [Diagnostics.ProcessStartInfo]::new()
                $psi.FileName = $exe
                $psi.Arguments = $cmdline
                $psi.UseShellExecute = $false    # inherit THIS process's (hidden) console: no new window
                $psi.WorkingDirectory = $cwd
                $p = [Diagnostics.Process]::Start($psi)
                if ($doWait) {
                    $p.WaitForExit()
                    $writer.WriteLine(('{"ok":true,"pid":' + $p.Id + ',"exit":' + $p.ExitCode + '}'))
                } else {
                    $writer.WriteLine(('{"ok":true,"pid":' + $p.Id + ',"exit":null}'))
                }
                $served++
                L ('spawn ' + $exe + ' wait=' + $doWait + ' pid=' + $p.Id)
            }
        }
        try { $server.WaitForPipeDrain() } catch { }
    } catch {
        L ('ERROR ' + $_.Exception.Message)
        try {
            if ($server -and $server.IsConnected) {
                $w = [IO.StreamWriter]::new($server)
                $w.AutoFlush = $true
                $w.WriteLine(('{"ok":false,"error":"' + ($_.Exception.Message -replace '"', '') + '"}'))
            }
        } catch { }
    } finally {
        try { if ($server) { $server.Disconnect(); $server.Dispose() } } catch { }
    }
}
