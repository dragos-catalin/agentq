# Build the resident hook client. Reproducible on purpose: the exe was first made with a one-off
# command line, so nobody could say what produced it.
#   pwsh -NoProfile -File build-client.ps1 [-Check]
# -Check compiles to a temp name and compares bytes against the client ON DISK - the INSTALLED name
# `hookc.exe` first, then the builder's `hookc4.exe` - so drift between the source and the binary the
# harness actually runs is detectable instead of assumed. It refuses LOUDLY when there is no client to
# compare against: a byte-compare against nothing is exactly the claim this flag exists to stop.
[CmdletBinding()]
param([switch]$Check, [string]$Out)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$src = Join-Path $here 'hookc4.c'
$exe = if ($Out) { $Out } else { Join-Path $here 'hookc4.exe' }
$gcc = (Get-Command gcc -EA SilentlyContinue).Source
if (-not $gcc) { throw 'gcc not found on PATH (mingw-w64)' }
$target = if ($Check) { Join-Path $here ("hookc4.check.{0}.exe" -f (Get-Date -Format 'HHmmss')) } else { $exe }
# -municode: wmain(); -O2; no console window is not needed (the harness owns the console).
# -Wl,--no-insert-timestamp: mingw stamps the PE header with the build time, so two builds of the SAME
# source differed (measured 2026-11-27: 7221F83F... vs C4243162..., identical length) and -Check's verdict
# was a coin flip. With the timestamp suppressed the same source gives byte-identical output (F45BD25D...),
# which is the only thing that makes -Check mean anything.
& $gcc -O2 -municode -Wall -Wextra '-Wl,--no-insert-timestamp' -o $target $src
if ($LASTEXITCODE -ne 0) { throw "gcc failed with $LASTEXITCODE" }
if ($Check) {
    # 2026-11-29: resolve what is actually installed. -Check used to hash `hookc4.exe` while every
    # installed machine has `hookc.exe` (install.ps1's map, README.md, resident-ensure.ps1 and
    # verify-resident.ps1 all name that one), so on this machine it threw "Cannot find path ...
    # hookc4.exe" instead of reporting drift - measured while the installed binary was in fact STALE
    # (BB981BF4... on disk vs C47BD0AB... built from the source).
    $onDisk = @((Join-Path $here 'hookc.exe'), (Join-Path $here 'hookc4.exe')) |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $onDisk) {
        Remove-Item $target -Force -ErrorAction SilentlyContinue
        throw ("-Check has nothing to compare against: found neither hookc.exe nor hookc4.exe in $here. " +
            "Build the client first: pwsh -NoProfile -File build-client.ps1 -Out hookc.exe")
    }
    $a = (Get-FileHash $target -Algorithm SHA256).Hash
    $b = (Get-FileHash $onDisk -Algorithm SHA256).Hash
    Remove-Item $target -Force
    Write-Host ("source {0}  {1}" -f (Get-Item $src).LastWriteTime, (Get-Item $src).Length)
    Write-Host ("built  sha256 $a")
    Write-Host ("on disk sha256 $b  ({0})" -f (Split-Path -Leaf $onDisk))
    Write-Host ("VERDICT: {0}" -f $(if ($a -eq $b) { 'in sync' } else { 'STALE - rebuild without -Check' }))
} else {
    $i = Get-Item $target
    Write-Host ("built {0}  {1} B  {2}" -f $i.Name, $i.Length, $i.LastWriteTime)
    Write-Host ("sha256 {0}" -f (Get-FileHash $target -Algorithm SHA256).Hash)
}
