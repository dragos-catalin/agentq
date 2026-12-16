#requires -version 7
<#
  test-wip-snapshot.ps1 - repo suite for ps/bin/wip-snapshot.ps1 (the shared-clone working-state snapshotter).

  Two parts:

  A. The behavioural contract (same intent as the live copy in ~/.copilot/bin): in a throwaway repo it
     proves a brand-new untracked file is captured in refs/backup/snapshot/<repo>/<ts>, survives
     `git gc --prune=now`, comes back byte-exact, and that the real index + working tree are never touched.

  B. REGRESSION CASES for the three defects a previous copy of this suite actually shipped, each PROVEN
     non-vacuous by MUTATION - a defective copy is built in scratch and the SAME assertion is shown to fail:
       D1  a PowerShell `function Git` shadows the git executable (Function > Application), so `& git` inside
           it recurses until the stack dies. Assertion: a real run completes and writes a ref.
           Mutation: the copy whose wrapper calls bare `git` must NOT complete / write a ref.
       D2  `(@(Git ...).Out)[0]` returns [System.Char] when git printed exactly one line (member enumeration
           collapses the 1-element Object[] to a String, and [0] indexes the characters). Assertion: a
           one-line read is a [String]. Mutation: the bad form is a [System.Char], so the assertion fails.
       D3  `git status --porcelain` collapses a brand-new directory to `?? docs/`, so a precondition that
           matches the new file's path can never be true. Assertion: -uall lists the file by name.
           Mutation: the default form yields only `?? docs/` and never names the file.

  Exit 0 when every case passes, 1 otherwise. -SuiteLog writes a step trace so a hang is diagnosable.
#>
param(
  [string]$Snapshotter = '',   # path to wip-snapshot.ps1; defaults to the repo copy, then the live copy
  [string]$SuiteLog = ''
)
$ErrorActionPreference = 'Stop'

$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$repoCopy = Join-Path (Split-Path $here -Parent) 'bin\wip-snapshot.ps1'
$liveCopy = Join-Path $env:USERPROFILE '.copilot\bin\wip-snapshot.ps1'
$snapScript = if ($Snapshotter) { $Snapshotter }
              elseif (Test-Path -LiteralPath $repoCopy) { $repoCopy }
              else { $liveCopy }
if (-not (Test-Path -LiteralPath $snapScript)) { Write-Host "FAIL: wip-snapshot.ps1 not found (looked at '$repoCopy' and '$liveCopy')"; exit 1 }

if (-not $SuiteLog) { $SuiteLog = Join-Path $env:TEMP ('wip-snapshot-suite-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log') }
function Step([string]$s) { try { Add-Content -LiteralPath $SuiteLog -Value ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $s) } catch { } }
Step "suite start; snapshotter=$snapScript; log=$SuiteLog"

# Invoke a .ps1 as a fully redirected child, with a hard wall-clock bound: a recursive copy must not be
# able to hang the suite (the shadowing defect hangs for minutes before it dies).
function Invoke-Bounded([string]$script, [string[]]$extra, [int]$timeoutMs) {
  $o = Join-Path $env:TEMP ('wip-bnd-out-' + [guid]::NewGuid().ToString('n') + '.txt')
  $e = Join-Path $env:TEMP ('wip-bnd-err-' + [guid]::NewGuid().ToString('n') + '.txt')
  $a = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script) + $extra
  $p = Start-Process pwsh -NoNewWindow -ArgumentList $a -RedirectStandardOutput $o -RedirectStandardError $e -PassThru
  $timedOut = -not $p.WaitForExit($timeoutMs)
  if ($timedOut) { try { $p.Kill() } catch { } }
  $rc = if ($timedOut) { $null } else { $p.ExitCode }
  $so = Get-Content -LiteralPath $o -Raw -ErrorAction SilentlyContinue
  $se = Get-Content -LiteralPath $e -Raw -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $o, $e -Force -ErrorAction SilentlyContinue
  Step "bounded $script timedOut=$timedOut rc=$rc out=$so err=$se"
  [pscustomobject]@{ rc = $rc; timedOut = $timedOut; out = "$so"; err = "$se" }
}

$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:pass++; Write-Host ("PASS  " + $name) }
  else { $script:fail++; Write-Host ("FAIL  " + $name + $(if ($detail) { "  -- $detail" } else { '' })) }
}

$root = Join-Path $env:TEMP ('wip-snapshot-suite-' + [guid]::NewGuid().ToString('n'))
$scratch = Join-Path $root 'demo-clone'
$tmpIdx = Join-Path $root 'idx'
$jsonl = Join-Path $root 'snapshots.jsonl'
# NEVER name a variable $suiteLog - PowerShell is case-insensitive, so it would BE $SuiteLog.
$innerLog = Join-Path $root 'snapshotter.log'
New-Item -ItemType Directory -Force -Path $scratch, $tmpIdx | Out-Null

# git.exe, never a bare `git`: a PowerShell function named Git shadows the external command (PowerShell is
# case-insensitive), so `& git` inside it recurses into itself until the stack dies (defect D1).
function Git([string[]]$a) { $out = @(& git.exe -C $scratch @a 2>&1 | ForEach-Object { "$_" }); [pscustomobject]@{ Rc = $LASTEXITCODE; Out = $out } }
function StatusText([string]$dir = $scratch) { (@(& git.exe -C $dir -c core.quotepath=off status --porcelain 2>&1) -join "`n") }
# First output line as a TRIMMED STRING: `(@(Git ...).Out)[0]` returns a Char when git printed exactly one
# line (Out is then a string, and [0] indexes the characters), which made .Trim() throw (defect D2).
function GitLine([string[]]$a) { return (@((Git $a).Out) | Where-Object { $_ } | Select-Object -First 1) -as [string] }

function New-Fixture([string]$repo) {
  & git.exe init -q $repo | Out-Null
  & git.exe -C $repo config user.email 'suite@example.invalid' | Out-Null
  & git.exe -C $repo config user.name 'wip-snapshot suite' | Out-Null
  & git.exe -C $repo config core.autocrlf false | Out-Null
  # List untracked files individually (not as `?? docs/`): the incident's shape was a NEW nested file.
  & git.exe -C $repo config status.showUntrackedFiles all | Out-Null
  [IO.File]::WriteAllText((Join-Path $repo 'base.txt'), "base`n", [Text.UTF8Encoding]::new($false))
  & git.exe -C $repo add -A | Out-Null
  & git.exe -C $repo commit -q -m 'base' | Out-Null
  New-Item -ItemType Directory -Force -Path (Join-Path $repo 'docs') | Out-Null
  [IO.File]::WriteAllText((Join-Path $repo 'docs\new-note.md'), $script:content, [Text.UTF8Encoding]::new($false))
}

try {
  $content = "# note`nline two`nline three (no trailing newline)"

  # ================= A. behavioural contract ====================================================
  New-Fixture $scratch
  $origBlob = "$(GitLine @('hash-object', '--no-filters', '--', (Join-Path $scratch 'docs\new-note.md')))".Trim()
  $statusBefore = StatusText
  $indexBefore = @((Git @('ls-files', '--cached')).Out) -join "`n"
  Check 'precondition: the new file is untracked and status is dirty' (($statusBefore -match 'docs/new-note\.md') -and ($indexBefore -notmatch 'new-note')) "status=<$($statusBefore -replace "`n", ' | ')>"

  $run = Invoke-Bounded $snapScript @('-Repo', $scratch, '-NoLock', '-IndexRoot', $tmpIdx, '-Jsonl', $jsonl, '-LogPath', $innerLog) 120000
  $statusAfter = StatusText
  $indexAfter = @((Git @('ls-files', '--cached')).Out) -join "`n"
  Check 'the run exits 0' ($run.rc -eq 0) "rc=$($run.rc) err=$($run.err)"
  Check 'the real index is untouched (ls-files --cached byte-identical, never learned the untracked path)' (($indexAfter -eq $indexBefore) -and ($indexAfter -notmatch 'new-note'))
  Check 'the working tree is untouched (status --porcelain byte-identical before/after)' ($statusAfter -eq $statusBefore)

  $ref = @((Git @('for-each-ref', '--sort=-creatordate', '--count', '1', '--format=%(refname)', 'refs/backup/snapshot/demo-clone/')).Out) |
    ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -First 1
  Check 'a refs/backup/snapshot/demo-clone/<ts> ref was created' ([bool]$ref) "ref=$ref"

  if ($ref) {
    & git.exe -C $scratch gc --prune=now --quiet | Out-Null
    $verify = (@(Git @('rev-parse', '--verify', '--quiet', "${ref}^{commit}")).Out) -join ''
    Check 'the ref still resolves after `git gc --prune=now`' ([bool]$verify.Trim()) "verify='$verify'"
    $shown = (@(Git @('show', "${ref}:docs/new-note.md")).Out) -join "`n"
    Check 'git show <ref>:<path> returns the captured content' ($shown.TrimEnd() -eq $content.TrimEnd()) "got='$shown'"
    $snapBlob = "$(GitLine @('rev-parse', "${ref}:docs/new-note.md"))".Trim()
    Check 'byte-exact: the snapshot blob id equals hash-object --no-filters of the file' ($snapBlob -eq $origBlob) "snap=$snapBlob orig=$origBlob"
  }

  $jl = if (Test-Path -LiteralPath $jsonl) { [IO.File]::ReadAllText($jsonl) } else { '' }
  Check 'one JSON line per repo was appended to the JSONL log with a ref' ($jl -match '"status":"ok"' -and $jl -match '"ref":"refs/backup/snapshot/demo-clone/')

  $before2 = @((Git @('for-each-ref', '--format=%(refname)', 'refs/backup/snapshot/demo-clone/')).Out).Count
  $null = Invoke-Bounded $snapScript @('-Repo', $scratch, '-NoLock', '-IndexRoot', $tmpIdx, '-Jsonl', $jsonl, '-LogPath', $innerLog) 120000
  $after2 = @((Git @('for-each-ref', '--format=%(refname)', 'refs/backup/snapshot/demo-clone/')).Out).Count
  Check 'a second run over an unchanged tree adds no ref (dedupe)' ($after2 -eq $before2) "before=$before2 after=$after2"

  # ================= B. defect regression cases (each PROVEN by mutation) =======================
  $snapText = [IO.File]::ReadAllText($snapScript)

  # ---- D1: a `function Git` that calls bare `git` recurses --------------------------------
  Check 'D1 guard: a real run completes and writes a ref (no shadowing recursion)' ($run.rc -eq 0 -and [bool]$ref) "rc=$($run.rc) ref=$ref"
  $mutRoot = Join-Path $root 'mut-d1'
  New-Item -ItemType Directory -Force $mutRoot | Out-Null
  $mutD1 = Join-Path $mutRoot 'mut-shadow.ps1'
  # The defect: the wrapper calls the (case-insensitive) bare `git`, i.e. itself. Every real invocation in
  # the live script is `& git.exe`, so this replacement is exactly the bug.
  [IO.File]::WriteAllText($mutD1, ($snapText -replace '& git\.exe ', '& git '), [Text.UTF8Encoding]::new($false))
  $mutD1Text = [IO.File]::ReadAllText($mutD1)
  Check 'D1 mutation: the introduced copy DOES contain a bare `& git ` invocation' ($mutD1Text -match '&\s*git\s+') 'no bare invocation was introduced'
  $mutRepo = Join-Path $mutRoot 'demo-clone'
  New-Fixture $mutRepo
  $d1 = Invoke-Bounded $mutD1 @('-Repo', $mutRepo, '-NoLock', '-IndexRoot', (Join-Path $mutRoot 'idx'), '-Jsonl', (Join-Path $mutRoot 's.jsonl'), '-LogPath', (Join-Path $mutRoot 's.log')) 20000
  $d1Ref = @((& git.exe -C $mutRepo for-each-ref --format='%(refname)' 'refs/backup/snapshot/') 2>$null | Where-Object { $_ -like 'refs/backup/snapshot/*' })
  Check 'D1 mutation: the shadowing copy does NOT complete / write a ref (the guard assertion FAILS on it)' ($d1.timedOut -or ($d1.rc -ne 0) -or ($d1Ref.Count -eq 0)) "timedOut=$($d1.timedOut) rc=$($d1.rc) refs=$($d1Ref.Count)"

  # ---- D2: `(@(...).Out)[0]` is a Char ------------------------------------------------------
  $d2good = GitLine @('rev-parse', 'HEAD')
  # The @() must wrap the WHOLE call, and .Out is taken on that array: member enumeration then collapses
  # the 1-element Out to a String and [0] indexes its characters (that is the defect, reproduced verbatim).
  $d2bad = (@((Git @('rev-parse', 'HEAD'))).Out)[0]
  Check 'D2 guard: a one-line git read is a [String]' ($null -ne $d2good -and $d2good.GetType().Name -eq 'String') "type=$($d2good.GetType().Name) val=<$d2good>"
  Step "D2 mutation value type=$($d2bad.GetType().FullName) value=<$d2bad>"
  Check 'D2 mutation: `(@(Git ...).Out)[0]` is a [System.Char] (the [String] assertion FAILS on it)' ($d2bad.GetType().Name -eq 'Char') "type=$($d2bad.GetType().Name)"

  # ---- D3: default porcelain collapses a new directory --------------------------------------
  $stAll = (@(& git.exe -C $scratch -c core.quotepath=off -c status.showUntrackedFiles=all status --porcelain 2>&1) -join "`n")
  $stDefault = (@(& git.exe -C $scratch -c core.quotepath=off -c status.showUntrackedFiles=normal status --porcelain 2>&1) -join "`n")
  Step "D3 all=<$($stAll -replace "`n", ' | ')> default=<$($stDefault -replace "`n", ' | ')>"
  Check 'D3 guard: -uall lists the new file inside a new directory by name' ($stAll -match 'docs/new-note\.md') "all=<$($stAll -replace "`n", ' | ')>"
  Check 'D3 mutation: the default form yields `?? docs/` and never names the file (the path assertion FAILS on it)' (($stDefault -match '(?m)^\?\? docs/?\s*$') -and ($stDefault -notmatch 'new-note')) "default=<$($stDefault -replace "`n", ' | ')>"
}
catch {
  Write-Host ("FAIL  suite crashed: " + $_.Exception.Message)
  $fail++
}
finally {
  if ($fail -eq 0) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
  else { Write-Host ("scratch kept for forensics: " + $root) }
}

Write-Host ("wip-snapshot suite: {0} passed, {1} failed" -f $pass, $fail)
Step ("suite end: {0} passed, {1} failed" -f $pass, $fail)
Write-Host ("step trace: " + $SuiteLog)
exit $(if ($fail) { 1 } else { 0 })
