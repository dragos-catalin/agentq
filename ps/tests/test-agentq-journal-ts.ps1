# The journal `ts` is free text appended by several tools into ONE file. A single non-ISO value (a
# stash stamp `20261123-045110`, a truncated time) used to make ParseUtc throw inside Read-Journal's
# `$since` filter, taking `agentq status`/`since` down fleet-wide (2026-11-29). Acceptance:
#  (1) a malformed `ts` is SKIPPED, never thrown; the valid entries still show;
#  (2) the writer refuses a non-ISO `ts` at write time and keeps the caller value under `stamp`;
#  (3) the janitor no longer passes its stash stamp as `ts`.
# Runs against THIS checkout (pass -Aq to point at another agentq.ps1), isolated in %TEMP%.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Continue'
$Aq = (Resolve-Path $Aq).Path
$binDir = Split-Path $Aq -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqjts-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_ENV_COPY = '1'; $env:AGENTQ_NO_PREP = '1'; $env:AGENTQ_NO_PRUNE = '1'
$env:AGENTQ_SESSION = 'reader'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'; $env:AGENTQ_CONFIG = $cfg
@{ taskSlotsPerRepo = 3; taskSlotsMachine = 5; minFreeCommitGB = 0; machineCap = 2; leaseDeadIdleMin = 60; leaseMaxIdleMin = 600
  machineCapAdaptive = @{ min = 2; max = 4; cpuLow = 101; cpuHigh = 200; minFreeRamGB = 0; minFreeCommitGB = 0; everySec = 0 }
  admission = @{ enabled = $true; probeMs = 400; window = 3; everySec = 0; staleSec = 300; maxHoldMin = 60 }
} | ConvertTo-Json -Depth 4 | Set-Content $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
$utf8 = [Text.UTF8Encoding]::new($false)

$repo = Join-Path $tmp 'repo'
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n", $utf8)
git -C $repo add -A; git -C $repo commit -qm init

Push-Location $repo
try {
  # One valid line and one malformed `ts` that sorts ABOVE any real ISO cut, so the cheap string
  # pre-filter KEEPS it and it reaches the exact ParseUtc filter - the crash the incident produced.
  $jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
  New-Item -ItemType Directory -Force (Split-Path $jf) | Out-Null
  $nowIso = [DateTime]::UtcNow.ToString('o')
  $good = @{ ts = $nowIso; event = 'acquired'; resource = 'build:repo'; session = 'x' } | ConvertTo-Json -Compress
  $bad = '{"ts":"99999999-999999","event":"janitor-prune","repo":"repo","ref":"stash@{0}","tool":"shared-clone-janitor"}'
  [IO.File]::WriteAllText($jf, ($good + "`n" + $bad + "`n"), $utf8)

  $out = @(& pwsh -NoProfile -File $Aq since -Hours 1 2>&1 | ForEach-Object { "$_" })
  $code = $LASTEXITCODE
  $joined = $out -join " | "
  Check 'since exits 0 with a malformed journal `ts` present' ($code -eq 0) "exit=$code out=$joined"
  Check 'no DateTime parse error leaks to the user' (-not @($out | Where-Object { $_ -match 'valid DateTime' }).Count) "out=$joined"
  Check 'the malformed line is skipped, the valid one still shows' (@($out | Where-Object { $_ -match 'acquired' }).Count -gt 0) "out=$joined"

  # Write-time guard: the janitor's Write-Journal steals a non-ISO `ts` into `stamp`.
  $jan = Join-Path $binDir 'shared-clone-janitor.ps1'
  $haveJan = Test-Path -LiteralPath $jan
  Check 'the janitor file is reachable beside agentq.ps1' $haveJan "missing $jan"
  if ($haveJan) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($jan, [ref]$null, [ref]$null)
    $fn = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-Journal' }, $true))
    Check 'the janitor defines Write-Journal (extracted by AST)' ($fn.Count -eq 1) "found=$($fn.Count)"
    if ($fn.Count -eq 1) {
      $jhome = Join-Path $tmp 'jcoord'; New-Item -ItemType Directory -Force $jhome | Out-Null
      $CoordRoot = $jhome; $Session = 'probe'; $Log = (Join-Path $tmp 'j.log'); $BackupRoot = $jhome
      Invoke-Expression $fn[0].Extent.Text
      Write-Journal @{ event = 'janitor-prune'; repo = 'r'; ref = 'stash@{0}'; ts = '20261123-045110'; tool = 'shared-clone-janitor' }
      # Read the RAW line: ConvertFrom-Json would turn an ISO `ts` into a [datetime] and render it in
      # the host culture, hiding the very shape this check pins.
      $raw = (Get-Content -LiteralPath (Join-Path $jhome 'journal.jsonl') -Raw).Trim()
      Check 'a non-ISO `ts` is rejected at write time (stamped ISO instead)' ($raw -match '"ts":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}') "line=$raw"
      Check 'the caller value is preserved under `stamp`, never lost' ($raw -match '"stamp":"20261123-045110"') "line=$raw"
    }
    Check 'the janitor no longer writes `ts = $row.ts`' (-not @(Select-String -LiteralPath $jan -Pattern 'ts = $row.ts' -SimpleMatch).Count) 'a caller still passes the stash stamp as ts'
  }
}
finally { Pop-Location; Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
if ($fail) { Write-Host "$fail check(s) failed"; exit 1 }
Write-Host 'all journal-ts checks passed'; exit 0
