# Test: spawn broker (ADR 0016 wave 1). Proves the ONE property the broker exists for, with the
# catcher PAUSED so a visible window can never be blamed on hiding:
#   CASE A (raw)    - a spawn out of a hidden-console pwsh via Start-Process (ShellExecute) opens a
#                     NEW VISIBLE window (title-verified);
#   CASE B (broker) - the SAME spawn sent through the broker opens NO window (the child inherits the
#                     broker's hidden console) - title-verified absence;
#   CASE C (contract) - the broker forwards the exit code (cmd /d /c exit 7 -> 7) and answers ping.
# The title match is what keeps the A/B honest on a loaded machine: other windows may come and go
# while the test runs, and they must not count.
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Ok([string]$n) { $script:pass++; Write-Output "PASS $n" }
function Bad([string]$n, [string]$w) { $script:fail++; Write-Output "FAIL $n - $w" }

$bin = (Resolve-Path (Join-Path $PSScriptRoot '..\bin')).Path
$clientLib = Join-Path $bin 'spawn-broker-client.ps1'
. $clientLib

$cs = @'
using System; using System.Runtime.InteropServices; using System.Text; using System.Collections.Generic;
public static class SpawnBrokerWin {
  public delegate bool EWP(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EWP cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  public static bool HasTitledConsole(string needle) {
    bool found = false;
    EnumWindows((h,l) => { var c = new StringBuilder(64); GetClassNameW(h,c,c.Capacity); var cn=c.ToString();
      if (cn!="ConsoleWindowClass" && cn!="CASCADIA_HOSTING_WINDOW_CLASS") return true;
      if (!IsWindowVisible(h)) return true;
      var t = new StringBuilder(300); GetWindowTextW(h,t,t.Capacity);
      if (t.ToString().IndexOf(needle, StringComparison.OrdinalIgnoreCase) >= 0) { found = true; return false; }
      return true; }, IntPtr.Zero);
        return found; }
    public static List<string> Consoles() {
        var o = new List<string>();
        EnumWindows((h,l) => { var c = new StringBuilder(64); GetClassNameW(h,c,c.Capacity); var cn=c.ToString();
            if (cn!="ConsoleWindowClass" && cn!="CASCADIA_HOSTING_WINDOW_CLASS") return true;
            if (!IsWindowVisible(h)) return true;
            var t = new StringBuilder(300); GetWindowTextW(h,t,t.Capacity);
            o.Add(cn + " | " + t.ToString()); return true; }, IntPtr.Zero);
        return o; } }
'@
if (-not ('SpawnBrokerWin' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp | Out-Null }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aqspawn-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$pipe = 'aqspawn-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
$pause = Join-Path $env:USERPROFILE '.copilot\bin\console-hide.pause'
$brokerProc = $null
$paused = $false

function Wait-Title([string]$needle, [int]$ms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $ms) {
        if ([SpawnBrokerWin]::HasTitledConsole($needle)) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}
function Dump-Consoles([string]$why) {
    Write-Output ('  dump (' + $why + '):')
    foreach ($w in [SpawnBrokerWin]::Consoles()) { Write-Output ('    ' + $w) }
}
function Run-Vbs([string]$inner) {
    $vbs = Join-Path $tmp ('launch-' + [guid]::NewGuid().ToString('N').Substring(0, 4) + '.vbs')
    # inner quotes MUST be doubled for VBScript, or wscript fails to parse the file
    $innerEsc = $inner.Replace('"', '""')
    $text = 'Set sh = CreateObject("WScript.Shell")' + "`r`n" + 'sh.Run "' + $innerEsc + '", 0, True' + "`r`n"
    [IO.File]::WriteAllText($vbs, $text, [Text.Encoding]::ASCII)
    & wscript.exe $vbs | Out-Null
}

try {
    # catcher PAUSED for the whole measurement (raw windows must stay visible)
    [IO.File]::WriteAllText($pause, 'spawn-broker test')
    $paused = $true
    Start-Sleep -Milliseconds 600

    # start the broker HIDDEN on a test pipe
    $brokerProc = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $bin 'spawn-broker.ps1'), '-PipeName', $pipe, '-LogPath', (Join-Path $tmp 'broker.log')) -WindowStyle Hidden -PassThru
    $ready = $false
    for ($i = 0; $i -lt 40 -and -not $ready; $i++) {
        $ping = Send-SpawnRequest -Exe 'cmd' -Cmdline '/d /c exit 0' -Wait $true -PipeName $pipe -TimeoutMs 2000
        if ($ping.ok) { $ready = $true } else { Start-Sleep -Milliseconds 250 }
    }
    if ($ready) { Ok 'broker answers on the pipe (spawn probe ok)' } else { Bad 'broker answers' 'no reply in 10 s' }

    # CASE A: raw Start-Process from a hidden-console parent -> a NEW VISIBLE window (title-verified)
    $raw = Join-Path $tmp 'caseRaw.ps1'
    @'
$host.UI.RawUI.WindowTitle = 'broker-test-raw'
Start-Process pwsh -ArgumentList @('-NoProfile', '-Command', "`$host.UI.RawUI.WindowTitle='broker-test-raw-child'; Start-Sleep 3") | Out-Null  # console-visible-ok: CASE A negative control - the raw spawn MUST open a visible titled window, because CASE B's "broker opened NO window" claim is measured against it (the catcher is paused above on purpose)
Start-Sleep -Milliseconds 600
'@ | Set-Content -LiteralPath $raw -Encoding UTF8
    Run-Vbs ('pwsh -NoProfile -ExecutionPolicy Bypass -File "' + $raw + '"')
    $sawRaw = Wait-Title 'broker-test-raw-child' 10000
    if ($sawRaw) { Ok 'CASE A: the raw spawn DID open a visible window (control is real)' }
    else { Bad 'CASE A: control' 'no titled window in 10 s - the control cannot prove anything'; Dump-Consoles 'case A' }
    # let the control window die on its own
    for ($i = 0; $i -lt 40 -and [SpawnBrokerWin]::HasTitledConsole('broker-test-raw-child'); $i++) { Start-Sleep -Milliseconds 250 }

    # CASE B: the same spawn THROUGH the broker -> NO window
    $viaBroker = Join-Path $tmp 'caseBroker.ps1'
    @"
. '$clientLib'
`$r = Send-SpawnRequest -Exe 'pwsh' -Cmdline '-NoProfile -Command "`$host.UI.RawUI.WindowTitle=''broker-test-broker-child''; Start-Sleep 3"' -Wait `$true -PipeName '$pipe'
if (-not `$r.ok) { exit 9 }
exit 0
"@ | Set-Content -LiteralPath $viaBroker -Encoding UTF8
    Run-Vbs ('pwsh -NoProfile -ExecutionPolicy Bypass -File "' + $viaBroker + '"')
    $sawBroker = Wait-Title 'broker-test-broker-child' 10000
    if (-not $sawBroker) { Ok 'CASE B: the broker spawn opened NO visible window' }
    else { Bad 'CASE B: broker spawn' 'a titled window appeared - the child did NOT inherit the hidden console'; Dump-Consoles 'case B' }

    # CASE C: exit-code forwarding
    $r7 = Send-SpawnRequest -Exe 'cmd' -Cmdline '/d /c exit 7' -Wait $true -PipeName $pipe -TimeoutMs 15000
    if ($r7.ok -and [int]$r7.exit -eq 7) { Ok 'CASE C: the broker forwards the exit code (7)' }
    else { Bad 'CASE C: exit code' ('reply=' + ($r7 | ConvertTo-Json -Compress)) }
} finally {
    if ($paused) { Remove-Item $pause -Force -ErrorAction SilentlyContinue }
    if ($brokerProc) { try { Stop-Process -Id $brokerProc.Id -Force -ErrorAction Stop } catch { } }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

Write-Output "spawn-broker: pass=$pass fail=$fail"
if ($fail -gt 0) { Write-Output 'SOME FAILED'; exit 1 }
Write-Output 'ALL PASS'
exit 0
