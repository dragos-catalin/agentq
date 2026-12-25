# runnable-tool.ps1 - resolve a command-line tool to a binary that actually RUNS in this process.
#
# WHY (2026-12-25, coordinator ba444d3f; ADR 0024 section 3). On the fleet's Windows host the WinGet `Links\<tool>.exe`
# entries are symlinks, and an agent process with a restricted token cannot traverse them: Windows RedirectionGuard
# (os error 448 - a host security mitigation, which is never bypassed or disabled). `& rg` then throws "Program 'rg.exe'
# failed to run", and PowerShell does not even report the 448: it says "StandardOutputEncoding is only supported when
# standard output is redirected". git-publish.ps1 and git-wip-snapshot.ps1 died on exactly that in every restricted
# process (suite `devbox tools`: 24/31). The real exe in the WinGet PACKAGE folder - the very file the link points to -
# is a plain file and runs.
#
# So a candidate counts only when RUNNING it (`<exe> --version`) exits 0; never by its name or its error text. PATH order
# first (every match, not just the first), then the newest WinGet package of the tool. No candidate runs -> THROW: the
# callers use rg for SECRET discovery (files to encrypt before a publish), where "no output" must never read as "nothing
# found". Dot-source it:  . (Join-Path $PSScriptRoot 'runnable-tool.ps1');  $rg = Resolve-RunnableTool rg 'BurntSushi.ripgrep'
function Resolve-RunnableTool([string]$Name, [string]$WingetPackage = '', [string[]]$VersionArgs = @('--version')) {
  $cands = [Collections.Generic.List[string]]::new()
  foreach ($c in @(Get-Command $Name -All -CommandType Application -ErrorAction SilentlyContinue)) {
    if ($c.Source -and -not $cands.Contains($c.Source)) { $cands.Add($c.Source) }
  }
  if ($IsWindows -and $WingetPackage -and $env:LOCALAPPDATA) {
    $pk = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    foreach ($d in @(Get-ChildItem -LiteralPath $pk -Directory -Filter "$WingetPackage*" -ErrorAction SilentlyContinue | Sort-Object Name)) {
      foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -Recurse -File -Filter "$Name.exe" -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)) {
        if (-not $cands.Contains($f.FullName)) { $cands.Add($f.FullName) }
      }
    }
  }
  $tried = [Collections.Generic.List[string]]::new()
  foreach ($c in $cands) {
    $ok = $false
    try { $null = & $c @VersionArgs 2>&1; $ok = ($LASTEXITCODE -eq 0) } catch { $ok = $false }
    if ($ok) { return $c }
    $tried.Add($c)
  }
  if (-not $cands.Count) { throw "$Name is not installed: not on PATH$(if ($WingetPackage) { ", and no WinGet package $WingetPackage" })" }
  throw "$Name is installed, but no copy of it can run in this process - an environment block (e.g. os error 448 on a WinGet link), not a result: $($tried -join '; ')"
}
