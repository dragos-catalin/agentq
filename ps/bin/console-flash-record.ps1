# Record runner for the console-flash catcher (v3.3, 2026-12-17).
#
# The catcher HIDES first and hands the forensic records to this one-shot process, because a CIM
# snapshot costs ~725 ms under load on this machine and it must never sit in the hide loop. The
# catcher writes a small JSON batch (the windows it just decided on) and launches this script hidden;
# this process takes ONE CIM snapshot, appends one record per window to the catch log, and exits.
# Records carry "deferred":true so an analysis can tell them from the in-loop (fast-table) records.
#
#   pwsh -NoProfile -File console-flash-record.ps1 -In <batch.json> [-LogPath <catch.jsonl>]
#
# The record schema matches the catcher's own (owner/ownerChain/ownerSrc/ownerCmd/class/title/state/
# hide/app/children/near). The 'recent' ring is not available here (it belongs to the catcher's
# session) and is written empty by design.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$In,
    [string]$LogPath = (Join-Path $PSScriptRoot 'console-flash-catch.jsonl')
)
$ErrorActionPreference = 'Continue'

try {
    if (-not (Test-Path -LiteralPath $In)) { exit 0 }
    $items = Get-Content -LiteralPath $In -Raw | ConvertFrom-Json
    if (-not $items) { exit 0 }

    $map = @{}
    foreach ($p in (Get-CimInstance Win32_Process -EA 0)) { $map[[int]$p.ProcessId] = $p }

    $consoleNames = 'pwsh.exe','powershell.exe','cmd.exe','node.exe','conhost.exe','OpenConsole.exe','WindowsTerminal.exe','wscript.exe','cscript.exe','python.exe','pythonw.exe','python3.exe','py.exe','git.exe','bash.exe','wsl.exe','WerFault.exe'
    $hosts = 'WindowsTerminal.exe','OpenConsole.exe','conhost.exe'

    function Chain([hashtable]$m, [int]$x) {
        $o = @()
        for ($i = 0; $i -lt 5 -and $x -gt 0 -and $m.ContainsKey($x); $i++) {
            $q = $m[$x]
            $o += ($q.Name + ':' + $x)
            $x = [int]$q.ParentProcessId
        }
        return ($o -join ' <- ')
    }
    function SrcChain([hashtable]$m, [int]$x) {
        for ($i = 0; $i -lt 7 -and $x -gt 0 -and $m.ContainsKey($x); $i++) {
            if ("$($m[$x].Name)" -match '(?i)^Code( - Insiders)?\.exe$') { return 'vscode' }
            $x = [int]$m[$x].ParentProcessId
        }
        return 'other'
    }

    $now = Get-Date
    foreach ($w in $items) {
        $wpid = [int]$w.pid
        $owner = $map[$wpid]
        $kids = @()
        if ($owner -and "$($owner.Name)" -in $hosts) {
            $kids = @(foreach ($p in $map.Values) {
                if ([int]$p.ParentProcessId -eq $wpid) { @{ pid = $p.ProcessId; name = $p.Name; cmd = ("$($p.CommandLine)" -replace '\s+',' '); created = $p.CreationDate } }
            })
        }
        $cutN = (Get-Date).AddSeconds(-10)
        $near = @(foreach ($p in $map.Values) {
            if ("$($p.Name)" -in $consoleNames -and $p.CreationDate -gt $cutN) {
                @{ pid = $p.ProcessId; ppid = $p.ParentProcessId; name = "$($p.Name)"; cmd = ("$($p.CommandLine)" -replace '\s+',' '); created = $p.CreationDate; chain = (Chain $map ([int]$p.ProcessId)); src = (SrcChain $map ([int]$p.ProcessId)) }
            }
        })
        $app = $null
        $apid = 0
        if ($w.PSObject.Properties['appPid'] -and $w.appPid) { $apid = [int]$w.appPid }
        if ($apid -gt 0 -and $map.ContainsKey($apid)) {
            $ap = $map[$apid]
            $app = @{ pid = $apid; name = "$($ap.Name)"; cmd = ("$($ap.CommandLine)" -replace '\s+',' '); chain = (Chain $map $apid) }
        }
        $rec = [ordered]@{
            ts          = $now.ToString('o')
            kind        = "$($w.kind)"
            hwnd        = "$($w.hwnd)"
            pid         = $wpid
            owner       = $(if ($owner) { "$($owner.Name)" } else { 'dead' })
            ownerChain  = (Chain $map $wpid)
            ownerSrc    = (SrcChain $map $wpid)
            ownerCmd    = $(if ($owner) { ("$($owner.CommandLine)" -replace '\s+',' ') } else { '' })
            class       = "$($w.cls)"
            title       = "$($w.title)"
            state       = "$($w.state)"
            hide        = "$($w.why)"
            app         = $app
            children    = $kids
            near        = $near
            recent      = @()
            deferred    = $true
        }
        try { Add-Content -LiteralPath $LogPath -Value ($rec | ConvertTo-Json -Compress -Depth 6) -Encoding utf8 -ErrorAction Stop } catch { }
    }
    exit 0
} catch {
    exit 1
} finally {
    Remove-Item -LiteralPath $In -Force -ErrorAction SilentlyContinue
}
