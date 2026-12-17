# A NETWORK git verb must never be awaited without a bound.
# 2026-11-28: `git -C <main> fetch -q origin main` inside `agentq land` sat 10 minutes with the child
# alive and ~0 CPU while the same command from another shell took 2.9 s, and an earlier one sat 55
# minutes - both holding `land:<repo>`, so every other agent waited behind a job whose log was 126
# bytes and could not be told apart from a hung one. git has no transfer timeout, so `Invoke-GitNet`
# (bin/agentq-v2.ps1) bounds it by wall clock, kills the child on expiry and sets $LASTEXITCODE=124.
# This suite proves BOTH halves: the wedge is killed and journaled, and a healthy fetch is untouched.
# The wedge is deterministic - an `ext::` remote whose helper sleeps - so the suite never depends on
# the network. Isolated in %TEMP%.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqgnet-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_NO_PREP = '1'
$env:AGENTQ_SESSION = 'test-G'
$cfg = Join-Path $tmp 'cfg.json'
New-Item -ItemType Directory -Force $tmp | Out-Null
# 5 s bound: the suite would otherwise inherit the 180 s production default and take minutes.
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0,"gitNetTimeoutSec":5}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function JournalLines {
  $f = Get-ChildItem -Path $tmp -Recurse -Filter 'journal.jsonl' -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $f) { return @() }
  @(Get-Content -LiteralPath $f.FullName -ErrorAction SilentlyContinue)
}
# Run an agentq verb with an OUTER bound, so a regression that hangs is a FAIL after a minute instead
# of a suite that never returns (the outer bound is ~12x the inner one).
function AqBounded([string[]]$VerbArgs, [int]$OuterMs) {
  $psi = [Diagnostics.ProcessStartInfo]::new('pwsh')
  foreach ($a in @('-NoProfile', '-File', $Aq) + $VerbArgs) { $psi.ArgumentList.Add($a) }
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.WorkingDirectory = $repo
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = [Diagnostics.Process]::Start($psi)
  $done = $p.WaitForExit($OuterMs)
  $sw.Stop()
  if (-not $done) { try { $p.Kill($true) } catch { } ; return @{ ms = [int]$sw.ElapsedMilliseconds; hung = $true; out = '' } }
  @{ ms = [int]$sw.ElapsedMilliseconds; hung = $false; out = ($p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd()) }
}

# ---- fixture: a repo that talks to a real origin, then an origin that sleeps forever -------------
$bare = Join-Path $tmp 'origin.git'; $repo = Join-Path $tmp 'repo'
git init -q --bare -b main $bare
git init -q -b main $repo
git -C $repo config user.email t@t; git -C $repo config user.name t; git -C $repo config core.autocrlf false
Set-Content (Join-Path $repo 'a.txt') 'a'
git -C $repo add a.txt; git -C $repo commit -qm init
git -C $repo remote add origin $bare
git -C $repo push -q -u origin main 2>$null
$hang = Join-Path $tmp 'hang.ps1'
Set-Content -LiteralPath $hang -Value 'param([string]$IgnoreSlots) ; Start-Sleep -Seconds 600' -Encoding ascii
git -C $repo config protocol.ext.allow always

# ---- 1. the wedge is killed, and it is journaled -------------------------------------------------
git -C $repo remote set-url origin "ext::pwsh -NoProfile -File $hang %S"
$r = AqBounded @('since', '-Hours', '1') 60000
Check 'a wedged network git is killed, not awaited' (-not $r.hung) "agentq since never returned within 60 s (it should fail at the 5 s bound)"
# LOAD HEADROOM (2026-12-02): the assertion proves the wedge is killed near the 5 s bound and NOT awaited for
# minutes. 40 s was only 8x the bound, and on a loaded machine the pwsh startup + the kill itself can pass it
# (measured: the gate runs 58 suites at -Parallel 4 beside ~130-215 other pwsh processes). 75 s keeps the
# MEANING (it is seconds, never minutes) while removing a pure process-startup flake.
Check 'the wedge costs about the bound, not minutes' (-not $r.hung -and $r.ms -lt 75000) "took $($r.ms) ms"
Check 'the caller kept going after the kill' ([bool]($r.out -match 'live queues')) 'the verb stopped at the fetch instead of carrying on'
$ev = @(JournalLines | Where-Object { $_ -match 'git-net-timeout' })
Check 'the kill is journaled as git-net-timeout' ($ev.Count -ge 1) 'no git-net-timeout line in the journal'
Check 'the journal names the verb it killed' ([bool](@($ev | Where-Object { $_ -match 'fetch' }).Count)) 'the event does not carry the git args'

# ---- 2. control: a healthy fetch is NOT killed and is not recorded as a timeout -------------------
# The property is "a HEALTHY verb is not killed" - NOT a latency. The 30 s bound it used before went RED
# on a loaded machine (measured 2026-12-01: a real fetch took 38 s with 200+ pwsh processes running,
# hung=False) - it measured the runner, not the code. The bound here is 60 s, so <55 s still proves the
# verb was NOT killed by the belt-and-braces, and the check still fails if the bound itself is broken.
git -C $repo remote set-url origin $bare
# The INNER bound (gitNetTimeoutSec) is what kills a verb, and 5 s was reachable by a HEALTHY local fetch
# on a loaded machine: measured 2026-12-17, a gate beside ~600 pwsh/python processes turned this suite red
# in every land with 'timeout events grew from 1 to 2' - the healthy fetch was killed and journaled, so
# the property under test held while the measurement was the runner's. Raise it for this half only (the
# wedge half above already ran with 5 s); the assertion still fails if the belt-and-braces kills the verb
# (a local fetch needs well under 55 s, and a kill would push the outer bound to 60 s).
'{"taskSlotsPerRepo":2,"taskSlotsMachine":3,"leaseDeadIdleMin":1,"leaseMaxIdleMin":5,"minFreeCommitGB":0,"gitNetTimeoutSec":60}' | Set-Content $cfg
$r2 = AqBounded @('since', '-Hours', '1') 60000
Check 'a healthy fetch completes within the bound (not killed)' (-not $r2.hung -and $r2.ms -lt 55000) "took $($r2.ms) ms hung=$($r2.hung)"
$ev2 = @(JournalLines | Where-Object { $_ -match 'git-net-timeout' })
Check 'a healthy fetch is not recorded as a timeout' ($ev2.Count -eq $ev.Count) "timeout events grew from $($ev.Count) to $($ev2.Count)"

# ---- 3. the OTHER half of the same defect: bin/git-autosync.ps1's G / Invoke-GitBounded ----------
# The daemon runs every 15 min x 24 repos, so an unbounded verb there is the same wedge with a
# 15-minute repetition trigger. G is the wrapper every call site uses: a NETWORK verb (first
# non-dash token in fetch|push|ls-remote|clone|pull) goes through Invoke-GitBounded, every LOCAL
# verb must stay byte-identical to `& git ...` because the callers parse ls-tree -r -z, cat-file
# and diff-tree. The two functions are extracted with the AST by NAME, so this never runs the
# daemon's main body and does not break when the file's line numbers move.
$auto = Join-Path $PSScriptRoot '..\bin\git-autosync.ps1'
$auto = (Resolve-Path $auto).Path
$autoAst = [System.Management.Automation.Language.Parser]::ParseFile($auto, [ref]$null, [ref]$null)
$fns = @($autoAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('G', 'Invoke-GitBounded') }, $true))
foreach ($fn in $fns) { . ([scriptblock]::Create($fn.Extent.Text)) }
Check 'git-autosync G and Invoke-GitBounded are extractable by AST' ($fns.Count -eq 2) "found $($fns.Count) of 2"

if ($fns.Count -eq 2) {
  # 3a. local verb: verbatim args, verbatim result (the callers parse it).
  $sha = G $repo rev-parse HEAD
  Check 'autosync local verb returns the sha' ("$sha" -match '^[0-9a-f]{40}$') "got '$sha'"
  $sha2 = G $repo -c core.autocrlf=false rev-parse HEAD
  Check 'autosync keeps arguments verbatim (a -c flag before the verb still reaches git)' ("$sha2" -match '^[0-9a-f]{40}$') "got '$sha2'"

  # 3b. network verb: still works, and returns git's lines.
  $ls = @(G $repo ls-remote origin)
  Check 'autosync network verb returns the refs' (@($ls | Where-Object { $_ -match 'refs/heads/main' }).Count -ge 1) "got '$($ls -join '|')'"
  Check 'autosync network verb succeeded' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"

  # 3c. the wedge: killed at the bound, exit 124, and the diagnostic goes to the stderr a job log keeps.
  git -C $repo remote set-url origin "ext::pwsh -NoProfile -File $hang %S"
  $env:AGENTQ_GIT_NET_TIMEOUT_SEC = '5'
  $errSw = [IO.StringWriter]::new(); $origErr = [Console]::Error; [Console]::SetError($errSw)
  try {
    $sw3 = [Diagnostics.Stopwatch]::StartNew()
    $null = G $repo fetch -q
    $sw3.Stop(); $killExit = $LASTEXITCODE
  } finally {
    [Console]::SetError($origErr); Remove-Item Env:\AGENTQ_GIT_NET_TIMEOUT_SEC -ErrorAction SilentlyContinue
  }
  Check 'autosync kills a wedged network verb at the bound' ($sw3.ElapsedMilliseconds -lt 75000) "took $($sw3.ElapsedMilliseconds) ms"
  Check 'autosync reports the kill as exit 124' ($killExit -eq 124) "exit=$killExit"
  Check 'autosync writes the kill diagnostic to stderr' ([bool]("$($errSw.ToString())" -match 'did not finish in 5s')) "stderr='$("$($errSw.ToString())".Trim())'"
  git -C $repo remote set-url origin $bare
  $null = G $repo fetch -q
  Check 'autosync control: a healthy fetch is not killed' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
}

# ---- 4. the enumeration: no network git verb is awaited unbounded ---------------------------------
# 2026-11-28: the wedge above existed in nine files across bin/ and hooks/. Sections 1-3 prove the
# wrappers bound; this one keeps the class CLOSED, because a new raw `git fetch` in any of these files
# is the same bug with a new address (it once held `land:<repo>` for 55 minutes). A network verb is
# allowed when the line goes through a wrapper (Invoke-GitNet / Invoke-GitBounded / autosync G) or
# carries the inline belt-and-braces (-c http.lowSpeedTime=), which abandons a transfer stalled below
# 1 KB/s for 30 s and keeps the caller's own `$LASTEXITCODE` semantics.
# $Allowed may only SHRINK, and is now EMPTY: deploy-clean.ps1's fetch carries the inline
# belt-and-braces, so every network verb in ps/bin + ps/hooks is bounded on its own line.
# Walk past `git`'s global options (and past a bare `G`) to the SUBCOMMAND, so `git stash push` is not
# mistaken for a network push and `git -c k=v fetch` is still seen as one.
function Get-NetGitSubcommand([string]$t) {
  $t = $t.Trim()
  if ($t.StartsWith('&')) { $t = $t.Substring(1).Trim() }
  $toks = @($t -split '\s+')
  if ($toks.Count -eq 0) { return '' }
  if ($toks[0] -eq 'G') { $i = 1 } elseif ($toks[0] -match '^git(\.exe)?$') { $i = 1 } else { return '' }
  if ($i -eq 0) { return '' }
  while ($i -lt $toks.Count) {
    $tk = $toks[$i].Trim('"', "'")
    if ($tk -in @('-C', '-c', '--git-dir', '--work-tree', '--namespace', '--exec-path', '-P')) { $i += 2; continue }
    if ($tk -like '--*=*' -or $tk.StartsWith('-')) { $i++; continue }
    break
  }
  if ($i -ge $toks.Count) { return '' }
  "$($toks[$i].Trim('"', "'"))"
}
$Allowed = @()   # paths below are relative to ps/; may only SHRINK, never grow
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$scan = @()
foreach ($dir in 'bin', 'hooks') {
  $scan += @(Get-ChildItem -Path (Join-Path $root $dir) -Filter '*.ps1' -File -ErrorAction SilentlyContinue)
}
Check 'the enumeration sees the real tree' ($scan.Count -ge 10) "found only $($scan.Count) *.ps1 under bin/ + hooks/ - wrong root?"
$raw = @(); $callersG = @(); $definersG = @()
foreach ($f in $scan) {
  $rel = ($f.FullName.Substring($root.Length + 1) -replace '\\', '/')
  $text = [IO.File]::ReadAllLines($f.FullName)
  $definesG = @($text | Where-Object { $_ -match '^\s*function\s+G\b' }).Count -gt 0
  if ($definesG) { $definersG += $rel }
  if ($Allowed -contains $rel) { continue }
  $n = 0
  foreach ($line in $text) {
    $n++
    $t = $line.Trim()
    # comments and prose ("git-autosync - keep a shared clone's branch...") are not invocations
    if (-not $t -or $t.StartsWith('#')) { continue }
    if ($t -match '^&?\s*G\s') { $callersG += "$rel`:$n" }
    $sub = Get-NetGitSubcommand $t
    if ($sub -notin @('fetch', 'push', 'ls-remote', 'pull', 'clone')) { continue }
    # a call through a wrapper is bounded by the wrapper (asserted in 4b and in section 3)
    if ($t -match '^\s*(&\s*)?(Invoke-GitNet|Invoke-GitBounded)\b') { continue }
    if ($t -match '^\s*(&\s*)?G\s' -and $definesG) { continue }
    if ($t -match 'http\.lowSpeedTime=') { continue }
    $raw += "$rel`:$n ($sub)"
  }
}
Check 'every network git verb in ps/bin + ps/hooks is bounded' ($raw.Count -eq 0) ("unbounded: " + ($raw -join ', '))
# The bare-`G` exemption above is only sound while every caller lives in a file that DEFINES G (whose
# definition is asserted bounded below). A caller in another file would be trusted for nothing.
$orphanG = @($callersG | Where-Object { $rel = ($_ -split ':')[0]; $definersG -notcontains $rel })
Check 'every file that calls the bare G wrapper defines it' ($orphanG.Count -eq 0) ("callers without a definition: " + ($orphanG -join ', '))

# 4b. git-publish.ps1's own G wrapper bounds the network verbs it is handed (it is a separate script
# and cannot see agentq-v2's Invoke-GitNet), so the enumeration above may trust a `G push` line.
$pubPath = Join-Path $root 'bin\git-publish.ps1'
$pubAst = [System.Management.Automation.Language.Parser]::ParseFile($pubPath, [ref]$null, [ref]$null)
$pubG = @($pubAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'G' }, $true))
Check 'git-publish G is extractable by AST' ($pubG.Count -eq 1) "found $($pubG.Count)"
Check 'git-publish G bounds the network verbs it runs' ($pubG.Count -eq 1 -and $pubG[0].Extent.Text -match 'http\.lowSpeedTime=') 'G would push/fetch without any transfer bound'

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Write-Host "fail=$fail"
exit ([int]($fail -gt 0))
