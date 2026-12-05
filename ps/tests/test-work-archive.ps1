# Behaviour tests for ps/bin/work-archive.ps1 - the archive stray-reaper writes agent work into before
# it deletes anything. Hermetic: a private temp archive ($env:AGENTQ_WORK_ARCHIVE) and a private source
# tree, both removed at the end. What must hold, and why:
#   (1) save -> restore is a byte-exact round trip, including a non-ASCII file name;
#   (2) regenerable trees (node_modules, .git) and over-size files are NOT stored but ARE listed in
#       ARCHIVE-SKIPPED.tsv, so a restore says what was there;
#   (3) a nested repository's UNPUSHED commit survives as a bundle that git can fetch back - this is the
#       work an interrupted agent loses when its scratch clone is deleted;
#   (4) Save-AgentWork never throws: a missing path returns Ok=$false with an error, which is what lets
#       the reaper fail closed;
#   (5) saving identical content twice stores one tree (dedup), and the index line is written.
[CmdletBinding()]
param([string]$Tool)
if (-not $Tool) { $Tool = Join-Path $PSScriptRoot '..\bin\work-archive.ps1' }
$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:Pass++; Write-Host "  PASS  $name" -ForegroundColor Green }
  else { $script:Fail++; Write-Host "  FAIL  $name$(if ($detail) { " -- $detail" })" -ForegroundColor Red }
}
if (-not (Test-Path -LiteralPath $Tool)) { Write-Host "work-archive.ps1 not found at $Tool" -ForegroundColor Red; exit 2 }
$Tool = (Resolve-Path -LiteralPath $Tool).Path

$root = Join-Path ([IO.Path]::GetTempPath()) ('work-archive-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$prevEnv = $env:AGENTQ_WORK_ARCHIVE
try {
  New-Item -ItemType Directory -Path $root | Out-Null
  $env:AGENTQ_WORK_ARCHIVE = Join-Path $root 'arch\agent-work.git'
  $src = Join-Path $root 'src'
  New-Item -ItemType Directory -Path (Join-Path $src 'sub\node_modules\pkg') -Force | Out-Null
  [IO.File]::WriteAllText((Join-Path $src 'plan.md'), "W1 canonical`n")
  [IO.File]::WriteAllText((Join-Path $src "sub\not$([char]0x0103).md"), "diacritice $([char]0x021B)`n", [Text.UTF8Encoding]::new($false))
  [IO.File]::WriteAllText((Join-Path $src 'sub\node_modules\pkg\index.js'), 'x')
  [IO.File]::WriteAllText((Join-Path $src 'PURPOSE.txt'), "purpose: test`n")
  $big = Join-Path $src 'big.bin'
  $fs = [IO.File]::Create($big); $fs.SetLength(2MB); $fs.Close()

  $repo = Join-Path $src 'clone'
  git init -q $repo 2>$null
  [IO.File]::WriteAllText((Join-Path $repo 'f.txt'), "one`n")
  git -C $repo add . 2>$null
  git -C $repo -c user.name=t -c user.email=t@example.invalid commit -qm 'unpushed work' 2>$null
  $head = (git -C $repo rev-parse HEAD).Trim()

  . $Tool -Library
  $r = Save-AgentWork -Path $src -Label 'suite' -MaxFileMB 1 -Source 'test'
  Check 'save succeeds' ($r.Ok -and $r.Ref -like 'refs/archive/*') "error: $($r.Error)"
  Check 'the nested repo is counted' ($r.Repos -eq 1) "repos=$($r.Repos)"

  $out = Join-Path $root 'out'
  & pwsh -NoProfile -File $Tool restore -Ref $r.Ref -To $out | Out-Null
  Check '(1) plan.md round-trips byte-exact' ((Test-Path (Join-Path $out 'plan.md')) -and ([IO.File]::ReadAllText((Join-Path $out 'plan.md')) -ceq "W1 canonical`n"))
  $na = Join-Path $out "sub\not$([char]0x0103).md"
  Check '(1) a non-ASCII file name round-trips' ((Test-Path -LiteralPath $na) -and ([IO.File]::ReadAllText($na) -ceq "diacritice $([char]0x021B)`n"))
  Check '(1) PURPOSE.txt is kept' (Test-Path (Join-Path $out 'PURPOSE.txt'))
  Check '(1) the nested repo working file is in the snapshot' (Test-Path (Join-Path $out 'clone\f.txt'))

  Check '(2) node_modules is not stored' (-not (Test-Path (Join-Path $out 'sub\node_modules')))
  Check '(2) an over-size file is not stored' (-not (Test-Path (Join-Path $out 'big.bin')))
  $tsv = Join-Path $out 'ARCHIVE-SKIPPED.tsv'
  $skip = if (Test-Path $tsv) { Get-Content -LiteralPath $tsv -Raw } else { '' }
  Check '(2) skipped entries are listed' (($skip -match 'node_modules') -and ($skip -match 'big\.bin\t\d+\tover-1-MB')) $skip

  $bundle = Join-Path $out 'ARCHIVE-GIT\clone.bundle'
  Check '(3) the unpushed commit is bundled' (Test-Path $bundle)
  if (Test-Path $bundle) {
    $back = Join-Path $root 'back'
    git init -q $back 2>$null
    git -C $back fetch -q $bundle 'refs/heads/*:refs/remotes/archived/*' 2>$null
    $got = (git -C $back rev-parse --verify -q "$head^{commit}" 2>$null)
    Check '(3) the bundle fetches the unpushed commit back' ("$got".Trim() -eq $head) "want $head got '$got'"
  }

  $bad = Save-AgentWork -Path (Join-Path $root 'does-not-exist') -Label 'missing'
  Check '(4) a missing path returns Ok=false with an error, no throw' ((-not $bad.Ok) -and $bad.Error)

  $r2 = Save-AgentWork -Path $src -Label 'suite' -MaxFileMB 1 -Source 'test'
  $t1 = (git --git-dir $env:AGENTQ_WORK_ARCHIVE rev-parse "$($r.Ref)^{tree}:plan.md").Trim()
  $t2 = (git --git-dir $env:AGENTQ_WORK_ARCHIVE rev-parse "$($r2.Ref)^{tree}:plan.md").Trim()
  Check '(5) identical content is stored once' ($r2.Ok -and $t1 -eq $t2 -and $r.Ref -ne $r2.Ref)
  $idx = Join-Path $root 'arch\index.jsonl'
  Check '(5) the index has one line per successful save' ((Test-Path $idx) -and @(Get-Content $idx).Count -eq 2)
} finally {
  $env:AGENTQ_WORK_ARCHIVE = $prevEnv
  Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "work-archive: $script:Pass passed, $script:Fail failed" -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $(if ($script:Fail) { 1 } else { 0 })
