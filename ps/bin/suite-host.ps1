# suite-host.ps1 - persistent suite host (ADR 0016, wave 1 prototype).
#
# WHY: the land pre-gate spawns one `pwsh` per suite (73 processes a run), each paying the process
# start + re-parse of the suite's dot-sourced libraries. A window surface shrinks with the process
# count (every spawn is a chance for the console-flash class), and the host concentrates the parse.
#
# WHAT wave 1 does (deliberately narrow, measured):
#   - runs each suite in its OWN child runspace inside this process, with a custom PSHost that
#     captures Write-Host output (the pipe output is captured as usual);
#   - saves/restores the process environment and the current directory around every suite
#     (measured: env and cwd changes leak process-wide);
#   - enforces a per-suite timeout (BeginInvoke + Wait + Stop);
#   - refuses (fail-closed) any suite that ends in a TOP-LEVEL `exit`: the exit code of a hosted
#     runspace is NOT observable (measured: probe rs-probe3 - `exit 5` leaves SetShouldExit
#     uncalled, state Completed, code lost), so a verdict taken from it would be a guess. Those
#     suites keep running through today's spawn path; the inventory (below) counts them.
#   - `-Probe` prints that inventory for a directory of suites.
#
# A suite is judged PASS iff nothing was thrown, the runspace completed, and no error was recorded.
# Output (pipe + host) is written per suite, so a human/CI can read the verdict evidence.
param(
    [string[]]$Suites,          # suite files to run (or with -Probe: ignored)
    [string]$List,              # file with one suite path per line (pwsh -File cannot bind arrays)
    [string]$Dir,               # directory of suites for -Probe (default: ..\tests next to this file)
    [switch]$Probe,             # inventory mode: classify every *.ps1 in -Dir, run nothing
    [string]$OutDir,            # where per-suite output + summary go
    [int]$TimeoutSec = 300,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'
$binRoot = $PSScriptRoot
if ($List) {
    if (-not (Test-Path -LiteralPath $List)) { Write-Output "suite-host: list file not found: $List"; exit 2 }
    $Suites = @(Get-Content -LiteralPath $List | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
}
if (-not $Dir) { $Dir = Join-Path (Split-Path -Parent $binRoot) 'tests' }
if (-not $OutDir) { $OutDir = Join-Path $env:TEMP ('suite-host-' + [guid]::NewGuid().ToString('N').Substring(0, 6)) }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# --- custom host -----------------------------------------------------------------------------
$cs = @'
using System; using System.Collections.Generic; using System.Collections.ObjectModel; using System.Globalization; using System.Management.Automation; using System.Management.Automation.Host; using System.Text;
public class SuiteHostUi : PSHostUserInterface {
    public StringBuilder Captured = new StringBuilder();
    public override PSHostRawUserInterface RawUI { get { return null; } }
    public override string ReadLine() { return ""; }
    public override System.Security.SecureString ReadLineAsSecureString() { return new System.Security.SecureString(); }
    public override void Write(string value) { Captured.Append(value); }
    public override void Write(ConsoleColor f, ConsoleColor b, string value) { Captured.Append(value); }
    public override void WriteLine(string value) { Captured.Append(value + "\n"); }
    public override void WriteLine(ConsoleColor f, ConsoleColor b, string value) { Captured.Append(value + "\n"); }
    public override void WriteErrorLine(string value) { Captured.Append(value + "\n"); }
    public override void WriteDebugLine(string message) { Captured.Append(message + "\n"); }
    public override void WriteProgress(long sourceId, ProgressRecord record) { }
    public override void WriteVerboseLine(string message) { Captured.Append(message + "\n"); }
    public override void WriteWarningLine(string message) { Captured.Append(message + "\n"); }
    public override Dictionary<string, PSObject> Prompt(string caption, string message, Collection<FieldDescription> descriptions) { return new Dictionary<string, PSObject>(); }
    public override int PromptForChoice(string caption, string message, Collection<ChoiceDescription> choices, int defaultChoice) { return defaultChoice; }
    public override System.Management.Automation.PSCredential PromptForCredential(string caption, string message, string userName, string targetName, PSCredentialTypes allowedCredentialTypes, PSCredentialUIOptions options) { return null; }
    public override System.Management.Automation.PSCredential PromptForCredential(string caption, string message, string userName, string targetName) { return null; }
}
public class SuiteHost : PSHost {
    public SuiteHostUi Capture = new SuiteHostUi();
    private Guid id = Guid.NewGuid();
    public override string Name { get { return "suite-host"; } }
    public override Version Version { get { return new Version(1, 0); } }
    public override Guid InstanceId { get { return id; } }
    public override PSHostUserInterface UI { get { return Capture; } }
    public override CultureInfo CurrentCulture { get { return CultureInfo.CurrentCulture; } }
    public override CultureInfo CurrentUICulture { get { return CultureInfo.CurrentUICulture; } }
    public override void EnterNestedPrompt() { }
    public override void ExitNestedPrompt() { }
    public override void NotifyBeginApplication() { }
    public override void NotifyEndApplication() { }
    public override void SetShouldExit(int exitCode) { }
}
'@
if (-not ('SuiteHost' -as [type])) { Add-Type -TypeDefinition $cs -Language CSharp | Out-Null }

# --- classification --------------------------------------------------------------------------
# A TOP-LEVEL exit = an ExitStatementAst whose nearest enclosing FunctionDefinitionAst is null.
# (Measured: even `& { exit 3 }` stops the whole pipeline, so only a function boundary protects us -
# and a function CALLED at top level still exits. Suites with any top-level exit are refused.)
function Get-SuiteShape([string]$path) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    $shape = [ordered]@{ topExit = 0; nestedExit = 0; parseErrors = ($errors.Count); atLine = 0 }
    if ($errors.Count -gt 0) { return $shape }
    $exits = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)
    foreach ($e in $exits) {
        $inFunction = $false; $p = $e.Parent
        while ($p) {
            if ($p -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFunction = $true; break }
            $p = $p.Parent
        }
        if ($inFunction) { $shape.nestedExit++ } else { $shape.topExit++; if (-not $shape.atLine) { $shape.atLine = $e.Extent.StartLineNumber } }
    }
    return $shape
}

if ($Probe) {
    $files = Get-ChildItem -LiteralPath $Dir -Filter '*.ps1' -File | Sort-Object Name
    $rows = foreach ($f in $files) {
        $s = Get-SuiteShape $f.FullName
        [ordered]@{ suite = $f.Name; hostable = ($s.topExit -eq 0 -and $s.parseErrors -eq 0); topExit = $s.topExit; nestedExit = $s.nestedExit; parseErrors = $s.parseErrors; firstExitLine = $s.atLine }
    }
    $hostable = @($rows | Where-Object { $_.hostable }).Count
    $refused = @($rows | Where-Object { -not $_.hostable }).Count
    if ($Json) {
        [ordered]@{ dir = $Dir; suites = @($rows).Count; hostable = $hostable; refused = $refused; rows = @($rows) } | ConvertTo-Json -Depth 6
    }
    else {
        Write-Output ("suite inventory: dir=$Dir suites=$(@($rows).Count) hostable=$hostable refused=$refused")
        foreach ($r in $rows) {
            $verdict = if ($r.hostable) { 'hostable' } else { 'REFUSED' }
            Write-Output ('  {0,-10} {1,-44} topExit={2} nestedExit={3}' -f $verdict, $r.suite, $r.topExit, $r.nestedExit)
        }
    }
    exit 0
}

if (-not $Suites -or @($Suites).Count -eq 0) {
    Write-Output 'suite-host: nothing to run (pass -Suites <files...> or -Probe)'
    exit 2
}

# --- run -------------------------------------------------------------------------------------
$envBefore = [Environment]::GetEnvironmentVariables()
$cwdBefore = (Get-Location).Path
$results = New-Object System.Collections.Generic.List[object]
# in -Json mode stdout must carry ONLY the JSON; progress goes to stderr
function Say([string]$msg) { if ($Json) { [Console]::Error.WriteLine($msg) } else { Write-Output $msg } }

foreach ($suite in $Suites) {
    $suite = (Resolve-Path -LiteralPath $suite).Path
    $name = [IO.Path]::GetFileNameWithoutExtension($suite)
    $shape = Get-SuiteShape $suite
    $rec = [ordered]@{ suite = $name; verdict = ''; ms = 0; threw = ''; hadErrors = $false; outFile = '' }
    if ($shape.topExit -gt 0) {
        $rec.verdict = 'refused-top-exit'
        Say ("REFUSED {0} - {1} top-level exit statement(s) (first at line {2}); hosted exit codes are not observable" -f $name, $shape.topExit, $shape.atLine)
        $results.Add([pscustomobject]$rec)
        continue
    }
    if ($shape.parseErrors -gt 0) {
        $rec.verdict = 'parse-error'
        Say ("FAIL {0} - suite does not parse ({1} errors)" -f $name, $shape.parseErrors)
        $results.Add([pscustomobject]$rec)
        continue
    }

    $hostObj = New-Object SuiteHost
    $rs = [RunspaceFactory]::CreateRunspace($hostObj)
    $rs.Open()
    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    $ps.AddCommand($suite) | Out-Null
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $handle = $ps.BeginInvoke()
    $done = $handle.AsyncWaitHandle.WaitOne([Math]::Max(1, $TimeoutSec) * 1000)
    $pipe = @(); $threw = ''
    if ($done) {
        try { $pipe = $ps.EndInvoke($handle) } catch { $threw = $_.Exception.Message }
        $rec.verdict = if ($threw) { 'fail' } elseif ($ps.HadErrors) { 'fail' } elseif ("$($ps.InvocationStateInfo.State)" -ne 'Completed') { 'fail' } else { 'pass' }
    }
    else {
        try { $ps.Stop() } catch { }
        $rec.verdict = 'timeout'
    }
    $sw.Stop()
    $rec.ms = $sw.ElapsedMilliseconds
    $rec.threw = $threw
    $rec.hadErrors = $ps.HadErrors

    $outFile = Join-Path $OutDir ($name + '.out.txt')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('=== host output (Write-Host) ===')
    [void]$sb.Append($hostObj.Capture.Captured.ToString())
    [void]$sb.AppendLine('=== pipeline output ===')
    foreach ($o in $pipe) { [void]$sb.AppendLine("$o") }
    if ($threw) { [void]$sb.AppendLine('=== threw ==='); [void]$sb.AppendLine($threw) }
    [IO.File]::WriteAllText($outFile, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    $rec.outFile = $outFile

    try { $ps.Dispose() } catch { }
    try { $rs.Close(); $rs.Dispose() } catch { }

    # restore the process state the suite may have changed (measured: both leak process-wide)
    foreach ($k in ([Environment]::GetEnvironmentVariables().Keys)) {
        if (-not $envBefore.Contains($k)) { Remove-Item ("Env:\" + $k) -ErrorAction SilentlyContinue }
    }
    foreach ($k in $envBefore.Keys) { Set-Item ("Env:\" + $k) -Value $envBefore[$k] -ErrorAction SilentlyContinue }
    if ((Get-Location).Path -ne $cwdBefore) { Set-Location -LiteralPath $cwdBefore }

    $verdictWord = switch ($rec.verdict) { 'pass' { 'PASS' } 'timeout' { 'TIMEOUT' } default { 'FAIL' } }
    Say ("{0} {1} ({2} ms) -> {3}" -f $verdictWord, $name, $rec.ms, $outFile)
    $results.Add([pscustomobject]$rec)
}

$passN = 0; $failN = 0; $timeoutN = 0; $refusedN = 0
foreach ($r in $results) {
    switch ("$($r.verdict)") {
        'pass' { $passN++ }
        'fail' { $failN++ }
        'parse-error' { $failN++ }
        'timeout' { $timeoutN++ }
        'refused-top-exit' { $refusedN++ }
    }
}
$summary = [ordered]@{
    suites = $results.Count
    pass = $passN
    fail = $failN
    timeout = $timeoutN
    refused = $refusedN
    outDir = $OutDir
    results = $results.ToArray()
}
$summaryPath = Join-Path $OutDir 'suite-host-summary.json'
[IO.File]::WriteAllText($summaryPath, ($summary | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
if ($Json) { $summary | ConvertTo-Json -Depth 6 } else { Write-Output ("suite-host: pass={0} fail={1} timeout={2} refused={3} summary={4}" -f $summary.pass, $summary.fail, $summary.timeout, $summary.refused, $summaryPath) }
if ($summary.fail -gt 0 -or $summary.timeout -gt 0) { exit 1 }
exit 0
