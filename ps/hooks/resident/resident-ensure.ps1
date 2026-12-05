# resident-ensure.ps1 - make sure a resident hook server is listening; optionally REPLACE a running one.
#
# Why this file exists: the resident server hosts hook-pre.ps1 IN-PROCESS and reads the guard text ONCE
# at startup, so a change to hook-pre.ps1 or to the server itself does nothing until the server is
# replaced. That staleness is exactly how the `startMs` defect (the server recording its own uptime as
# the call's start, read by `agentq slo` as 318 162 h/day) outlived a first fix attempt. The launcher
# used to live only inside the installed session-start.ps1; it is here so it is version-controlled and
# so `install.ps1` can reuse it to restart the server after a code change.
#
# Silent by default (session-start.ps1 calls it and ANY stdout would corrupt the hook's JSON reply).
# Pass -Restart to stop the running server and start a fresh one; that mode prints one status line,
# which install.ps1 shows.
[CmdletBinding()]
param([switch]$Restart)
$ErrorActionPreference = 'Continue'

$here = $PSScriptRoot
$client = Join-Path $here 'hookc.exe'
$srv = Join-Path $here 'resident-server.ps1'
# Two roles share the server script: `pre` hosts hook-pre.ps1 (preToolUse, client hookc.exe) and `post`
# hosts hook-post.ps1 (postToolUse, client hookc-post.exe - the same binary under a name that selects
# post mode). One server process serves ONE request at a time, so the pre role runs several processes on
# the same pipe name (CODAI_HOOK_SERVERS, default 2): parallel agents no longer queue behind each other.
$preCount = 2
if ($env:CODAI_HOOK_SERVERS -match '^\d+$' -and [int]$env:CODAI_HOOK_SERVERS -ge 1) { $preCount = [int]$env:CODAI_HOOK_SERVERS }
$roles = @(
    [pscustomobject]@{ Pipe = 'codai-hookc'; Guard = 'hook-pre.ps1'; Count = $preCount; Client = $client }
    [pscustomobject]@{ Pipe = 'codai-hookc-post'; Guard = 'hook-post.ps1'; Count = 1; Client = (Join-Path $here 'hookc-post.exe') }
)

# The client is a compiled artifact (build-client.ps1); without it the harness command is the classic
# `powershell.exe -File hook-pre.ps1`, which is exactly what ran before the resident path existed.
if (-not (Test-Path -LiteralPath $client)) {
    if ($Restart) { "resident: no client at $client - nothing to do" }
    return
}
if (-not (Test-Path -LiteralPath $srv)) {
    if ($Restart) { "resident: missing $srv" }
    return
}

# CIM, not Get-Process: Get-Process exposes NO CommandLine in pwsh 7, so such a filter matches nothing
# and would start a duplicate server (measured 2026-11-25). Match on the server path.
function Get-ResidentServers {
    $needle = $srv.ToLowerInvariant()
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { "$($_.CommandLine)".ToLowerInvariant().Contains($needle) })
}
# The pipe name is matched EXACTLY: `-like '*codai-hookc*'` also matched codai-hookc-post, so a running
# post server would have hidden a dead pre server.
function Test-HookPipe([string]$Name) {
    @([IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -ieq "\\.\pipe\$Name" }).Count -gt 0
}
function Test-Role($Role, $Proc) {
    $cl = "$($Proc.CommandLine)"
    $cl -match ("(?i)-PipeName\s+'?" + [regex]::Escape($Role.Pipe) + "'?(\s|$)")
}

$hooksDir = Split-Path -Parent $here
$active = @($roles | Where-Object { Test-Path -LiteralPath (Join-Path $hooksDir $_.Guard) })
$running = @()
if ($Restart) {
    foreach ($p in Get-ResidentServers) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 300
} else {
    # Fast path for session-start: every pipe present = nothing to do, and no CIM query (~1 s under load).
    if (@($active | Where-Object { -not (Test-HookPipe $_.Pipe) }).Count -eq 0) { return }
    $running = Get-ResidentServers
}

$started = @()
foreach ($r in $active) {
    if (-not (Test-Path -LiteralPath $r.Client)) { continue }
    $have = @($running | Where-Object { Test-Role $r $_ }).Count
    for ($n = $have; $n -lt $r.Count; $n++) {
        Start-Process pwsh -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $srv, '-GuardName', $r.Guard, '-PipeName', $r.Pipe, '-HostMode', 'subst', '-Instance', "$n") -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
        $started += "$($r.Pipe)#$n"
    }
}
if ($Restart) { "resident: started hook servers $($started -join ', ')" }