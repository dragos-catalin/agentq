# Console-flash catcher (permanent): names the app that opens a VISIBLE console window.
#
# Why it exists: a brief window watcher cannot catch a flash that lasts a second; this one runs
# continuously (scheduled task, restarted within 15 min if it ever dies) and, for every new console
# window it sees, records the window class/title/focus AND the console-family processes created in
# the previous ~30 s with their command lines - that is what identifies the culprit (0 processes
# are resolved from names; a stale ring is useless).
#
# Design notes (measured 2026-12-16): SetWinEventHook(EVENT_OBJECT_SHOW) misses a window whose
# first Show happens off-screen, so a sweep of visible windows of classes
# ConsoleWindowClass / CASCADIA_HOSTING_WINDOW_CLASS / PseudoConsoleWindow / #32770 runs beside it.
# Counting WindowsTerminal/OpenConsole processes proves NOTHING (a hidden console spawns them too);
# only IsWindowVisible on those classes counts. The ring is polled every 2 s because a 1 s WMI
# sweep costs more than it buys at this machine's process churn.
#
# Launched hidden by the scheduled task through wscript + hidden-run.vbs; it never opens a window
# itself and never blocks anything. Log: <script dir>\console-flash-catch.jsonl (rotated at 64 MB).
param(
    [int]$PollSec = 2,
    [int]$SweepSec = 1,
    [int]$NearSec = 10,
    [string]$LogPath = (Join-Path $PSScriptRoot 'console-flash-catch.jsonl')
)
$ErrorActionPreference = 'Continue'

$cs = @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class FlashCatcher {
    public delegate void WinEventDelegate(IntPtr h, uint e, IntPtr w, int o, int c, uint t, uint m);
    public delegate bool EnumWindowsProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern IntPtr SetWinEventHook(uint a, uint b, IntPtr m, WinEventDelegate cb, uint p, uint t, uint f);
    [DllImport("user32.dll")] public static extern bool UnhookWinEvent(IntPtr h);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h, uint f);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    public static List<string> Q = new List<string>();
    public static readonly object L = new object();
    public static string Describe(IntPtr h) {
        var cls = new StringBuilder(256); GetClassNameW(h, cls, cls.Capacity);
        var t = new StringBuilder(1024); GetWindowTextW(h, t, t.Capacity);
        uint pid; GetWindowThreadProcessId(h, out pid);
        bool fg = (GetForegroundWindow() == h);
        return h.ToInt64()+"\u0001"+pid+"\u0001"+cls+"\u0001"+t.ToString().Replace("\r"," ").Replace("\n"," ")+"\u0001"+(fg?"fg":"bg");
    }
    public static void OnShow(IntPtr h, uint e, IntPtr w, int o, int c, uint t, uint m) {
        if (o != 0) return;
        if (GetAncestor(w, 2) != w) return;
        lock (L) { Q.Add(Describe(w)); }
    }
    public static IntPtr Hook = IntPtr.Zero;
    public static WinEventDelegate Cb = new WinEventDelegate(OnShow);
    public static void Install() { Hook = SetWinEventHook(0x8002, 0x8002, IntPtr.Zero, Cb, 0, 0, 0); }
    public static void Remove() { if (Hook != IntPtr.Zero) UnhookWinEvent(Hook); }
    public static List<string> Sweep() {
        var f = new List<string>();
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            var cls = new StringBuilder(256); GetClassNameW(h, cls, cls.Capacity);
            var cn = cls.ToString();
            if (cn == "ConsoleWindowClass" || cn == "CASCADIA_HOSTING_WINDOW_CLASS" || cn == "PseudoConsoleWindow" || cn == "#32770")
                f.Add(Describe(h));
            return true;
        }, IntPtr.Zero);
        return f;
    }
}
'@
if (-not ('FlashCatcher' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp | Out-Null }

function W([string]$s) {
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 64MB) {
            Move-Item $LogPath ($LogPath + '.1') -Force -ErrorAction SilentlyContinue
        }
        Add-Content -LiteralPath $LogPath -Value $s -Encoding utf8 -ErrorAction Stop
    } catch { }
}
function J($o) { W ($o | ConvertTo-Json -Compress -Depth 6) }

$consoleNames = 'pwsh.exe','powershell.exe','cmd.exe','node.exe','conhost.exe','OpenConsole.exe','WindowsTerminal.exe','wscript.exe','cscript.exe','python.exe','pythonw.exe','python3.exe','py.exe','git.exe','bash.exe','wsl.exe','WerFault.exe'
$hosts = 'WindowsTerminal.exe','OpenConsole.exe','conhost.exe'

$ring = New-Object System.Collections.Generic.List[object]
$lastPoll = Get-Date
$lastSweep = (Get-Date).AddSeconds(5)
$seen = @{}
$seq = 0

[FlashCatcher]::Install() | Out-Null
J ([ordered]@{ ts=(Get-Date -Format o); kind='start'; ver=2; pid=$PID; pollSec=$PollSec; sweepSec=$SweepSec; nearSec=$NearSec })

# Heartbeat: the ensure script (scheduled every 15 min) decides on THIS file's freshness instead of
# scanning process command lines - a scan cannot tell this script from its own ensure/job wrappers,
# whose command lines contain this path too (measured 2026-12-16: it counted 2-3 "instances").
$hb = Join-Path $PSScriptRoot 'console-flash-catcher.hb'
$lastHb = [DateTime]::MinValue
function Beat {
    $script:lastHb = Get-Date
    try { [IO.File]::WriteAllText($hb, $PID.ToString()) } catch { }
}
Beat

function Dump-Window([string]$kind, [string]$hwnd, [int]$wpid, [string]$cls, [string]$title, [string]$state) {
    # v2 (2026-12-16 evening): attribution is read from ONE process-table snapshot taken here, so a
    # parent that dies a moment later is still named - the whole reason a transient flash used to land
    # as owner=dead with an empty chain. Each near entry carries its parent chain and a src tag
    # ('vscode' when the chain reaches the editor, 'other' otherwise): an integrated terminal never
    # pops a window, so an 'other' entry next to a WINDOW event IS the suspect.
    $map = @{}
    foreach ($p in (Get-CimInstance Win32_Process -EA 0)) { $map[[int]$p.ProcessId] = $p }
    $chainOf = {
        param([int]$x)
        $o = @()
        for ($i = 0; $i -lt 5 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
            $q = $map[$x]
            $o += ($q.Name + ':' + $q.ProcessId)
            $x = [int]$q.ParentProcessId
        }
        return ($o -join ' <- ')
    }
    $srcOf = {
        param([int]$x)
        for ($i = 0; $i -lt 7 -and $x -gt 0 -and $map.ContainsKey($x); $i++) {
            $nm = $map[$x].Name
            if ($nm -match '(?i)^Code( - Insiders)?\.exe$') { return 'vscode' }
            $x = [int]$map[$x].ParentProcessId
        }
        return 'other'
    }
    $owner = $map[[int]$wpid]
    $kids = @()
    if ($owner -and $owner.Name -in $hosts) {
        $kids = @(foreach ($p in $map.Values) {
            if ([int]$p.ParentProcessId -eq $wpid) { @{ pid = $p.ProcessId; name = $p.Name; cmd = ($p.CommandLine -replace '\s+',' '); created = $p.CreationDate } }
        })
    }
    $cutN = (Get-Date).AddSeconds(-$NearSec)
    $near = @(foreach ($p in $map.Values) {
        if ($p.Name -in $consoleNames -and $p.CreationDate -gt $cutN) {
            @{ pid = $p.ProcessId; ppid = $p.ParentProcessId; name = $p.Name; cmd = ($p.CommandLine -replace '\s+',' '); created = $p.CreationDate; chain = (& $chainOf ([int]$p.ProcessId)); src = (& $srcOf ([int]$p.ProcessId)) }
        }
    })
    $nowT = Get-Date
    $recent = @(foreach ($r in $ring.ToArray()) {
        if ($r.t -gt $nowT.AddSeconds(-5)) {
            @{ at = $r.t.ToString('HH:mm:ss.fff'); pid = $r.pid; name = $r.name; cmd = $r.cmd; chain = (& $chainOf ([int]$r.pid)); src = (& $srcOf ([int]$r.ppid)) }
        }
    })
    J ([ordered]@{ ts=$nowT.ToString('o'); kind=$kind; hwnd=$hwnd; pid=$wpid; owner=$(if($owner){$owner.Name}else{'dead'}); ownerChain=$(& $chainOf ([int]$wpid)); ownerSrc=$(& $srcOf ([int]$wpid)); ownerCmd=$(if($owner){($owner.CommandLine -replace '\s+',' ')}else{''}); class=$cls; title=$title; state=$state; children=$kids; near=$near; recent=$recent })
}

try {
    while ($true) {
        $now = Get-Date
        if (($now - $lastPoll).TotalSeconds -ge $PollSec) {
            $filter = ($consoleNames | ForEach-Object { "Name='$_'" }) -join ' OR '
            foreach ($p in (Get-CimInstance Win32_Process -Filter $filter -EA 0)) {
                if ($p.CreationDate -gt $lastPoll.AddSeconds(-1)) {
                    $ring.Add([ordered]@{ t=$now; pid=$p.ProcessId; ppid=$p.ParentProcessId; name=$p.Name; cmd=($p.CommandLine -replace '\s+',' ') })
                    $seq++
                }
            }
            $lastPoll = $now
            $cut = $now.AddSeconds(-60)
            while ($ring.Count -gt 0 -and $ring[0].t -lt $cut) { $ring.RemoveAt(0) }
            if ($ring.Count -gt 400) { $ring.RemoveRange(0, $ring.Count - 400) }
        }

        $batch = $null
        if (((Get-Date) - $lastHb).TotalSeconds -ge 20) { Beat }
        [System.Threading.Monitor]::Enter([FlashCatcher]::L)
        try { if ([FlashCatcher]::Q.Count -gt 0) { $batch = [FlashCatcher]::Q.ToArray(); [FlashCatcher]::Q.Clear() } } finally { [System.Threading.Monitor]::Exit([FlashCatcher]::L) }
        if ($batch) {
            foreach ($row in $batch) {
                $f = $row.Split([char]1)
                $cls = $f[2]
                if ($cls -notin 'ConsoleWindowClass','CASCADIA_HOSTING_WINDOW_CLASS','PseudoConsoleWindow','#32770') { continue }
                $key = 'S|' + $f[0] + '|' + $f[3]
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                Dump-Window 'WINDOW' $f[0] ([int]$f[1]) $cls $f[3] $(if ($f.Count -gt 4) { $f[4] } else { '' })
            }
        }

        if (($now - $lastSweep).TotalSeconds -ge $SweepSec) {
            $lastSweep = $now
            foreach ($row in [FlashCatcher]::Sweep()) {
                $f = $row.Split([char]1)
                $key = 'S|' + $f[0] + '|' + $f[3]
                if ($seen.ContainsKey($key)) { continue }
                $seen[$key] = $true
                Dump-Window 'SWEEP' $f[0] ([int]$f[1]) $f[2] $f[3] $f[4]
            }
        }
        Start-Sleep -Milliseconds 120
    }
} finally {
    [FlashCatcher]::Remove() | Out-Null
    J ([ordered]@{ ts=(Get-Date -Format o); kind='stop'; polls=$seq })
}
