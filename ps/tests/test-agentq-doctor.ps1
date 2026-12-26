# ADR 0009 stage 0 (OQ-011): `agentq doctor` - a READ-ONLY health report (stale index locks, empty
# package-store folders, install/config drift, dead lease owners, dead jobs and keepers, old marks,
# state size). Section 18 covers the two pre-flight flags added 2026-11-25 (-Only <check[,check]> runs a
# subset and REFUSES an unknown name with exit 2; -Quiet prints the findings only), with a mutation
# proving the refusal is what produces that exit code. Every case asserts the row AND the exit code.
# Isolated in %TEMP%; the installed copy and
# the source checkout are fakes (AGENTQ_INSTALL_DIR, -Src), scheduled tasks are skipped.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqdr-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$coord = Join-Path $tmp 'coord'; $wt = Join-Path $tmp 'wt'; $inst = Join-Path $tmp 'inst'; $srcPs = Join-Path $tmp 'src\ps'
$cfg = Join-Path $tmp 'cfg.json'
$envSet = 'AGENTQ_HOME', 'CODAI_WT_ROOT', 'AGENTQ_CONFIG', 'AGENTQ_NO_SIGNAL', 'AGENTQ_NO_REGISTRY', 'AGENTQ_SESSION', 'AGENTQ_INSTALL_DIR', 'AGENTQ_DOCTOR_NO_TASKS', 'AGENTQ_DOCTOR_NO_MEMORY', 'AGENTQ_GIT_AUTOSYNC'
$env:AGENTQ_HOME = $coord
$env:CODAI_WT_ROOT = $wt
$env:AGENTQ_CONFIG = $cfg
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_SESSION = 'test-doctor'
$env:AGENTQ_INSTALL_DIR = $inst
$env:AGENTQ_DOCTOR_NO_TASKS = '1'
$env:AGENTQ_DOCTOR_NO_MEMORY = '1'
$env:AGENTQ_DOCTOR_NO_STALE = '1'
foreach ($v in 'AGENTQ_SRC', 'AGENTQ_DOCTOR_FAULT', 'AGENTQ_DOCTOR_SERIAL', 'AGENTQ_SYSTEM_HOME', 'AGENTQ_GIT_AUTOSYNC') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force $tmp | Out-Null
# leaseIdleMin 120: the dead-owner fixture is idle 45 min; ADR 0012 made a dead owner stale at
# leaseIdleMin (45), which put the fixture exactly ON the threshold and turned a warning into a
# problem. 120 keeps the fixture "aged but not stale" (the behaviour these checks assert).
$cfgText = '{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"leaseIdleMin":120,"minFreeCommitGB":0}'
[IO.File]::WriteAllText($cfg, $cfgText)
$fail = 0
$script:code = 0; $script:raw = ''
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
# doctor -Json -> the report object (rows are asserted on); $script:raw keeps the text for failure output
function DJ {
  $script:raw = AQ doctor -Json @args
  $line = @($script:raw -split "`n" | Where-Object { $_ -match '^\{.*"rows"' }) | Select-Object -Last 1
  if ($line) { $line | ConvertFrom-Json } else { $null }
}
function Rows($rep, [string]$check, [string]$status) { if (-not $rep) { return @() }; @($rep.rows | Where-Object { $_.check -eq $check -and $_.status -eq $status -and $_.kind -ne 'summary' }) }
function Put([string]$file, [string]$text) { [IO.Directory]::CreateDirectory((Split-Path -Parent $file)) | Out-Null; [IO.File]::WriteAllText($file, $text) }
function Sha([string]$file) { (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash }
function Ago([double]$min) { [DateTime]::UtcNow.AddMinutes(-$min) }
function Get-DeadPid { for ($c = 4194300; $c -gt 1000; $c -= 4) { if (-not (Get-Process -Id $c -ErrorAction SilentlyContinue)) { return $c } }; throw 'no free pid' }
# The REGISTERED check list, read from the tool's own usage refusal (`-Only <unknown>` names it on
# stderr). Case 12 asserts that every registered check produced a row; deriving the list here is what
# keeps that assertion from going stale - the previous form counted summaries against a constant, which
# broke twice (ADR 0012, the machine-memory skip) and was stale again on 2026-12-18 (20 checks, a
# constant of 11, red in CI and locally).
function Get-RegisteredChecks {
  $out = AQ doctor -Only '__doctor_suite__nosuch__'
  $line = @($out -split "`n" | Where-Object { $_ -match '^\s*checks: ' }) | Select-Object -First 1
  if (-not $line) { return @() }
  @(($line -replace '^\s*checks:\s*', '') -split ',\s*' | Where-Object { $_ })
}

# ---- fixtures --------------------------------------------------------------------------------
$coreSrc = [ordered]@{ 'bin\agentq.ps1' = "# core A`n"; 'bin\agentq-v2.ps1' = "# core B`n"; 'hooks\run-build.ps1' = "# hook C`n" }
$cfgSrc = '{"machineCap":2,"journalRotateMB":64,"pinned":{"alpha":["one"]}}'
function Write-Manifest {
  $files = [ordered]@{}
  foreach ($rel in @($coreSrc.Keys) + 'bin\agentq-config.json') { $files[$rel] = Sha (Join-Path $inst $rel) }
  # a hash in lower case must still match (the installer's casing is its own business)
  $files['bin\agentq.ps1'] = $files['bin\agentq.ps1'].ToLowerInvariant()
  Put (Join-Path $inst 'bin\agentq-install.json') ([ordered]@{ src = $srcPs; sha = ''; at = [DateTime]::UtcNow.ToString('o'); files = $files } | ConvertTo-Json)
}
# Clean state: empty coord, no slots, installed copy == source checkout == manifest.
function Reset-State {
  foreach ($d in $coord, $wt, $inst, (Join-Path $tmp 'src'), (Join-Path $tmp 'gd')) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
  # a state folder that has been used before: agentq creates these four on any first call
  foreach ($d in $coord, $wt, (Join-Path $coord 'queues'), (Join-Path $coord 'marks'), (Join-Path $coord 'leases'), (Join-Path $coord 'releases')) { New-Item -ItemType Directory -Force $d | Out-Null }
  foreach ($rel in $coreSrc.Keys) { Put (Join-Path $srcPs $rel) $coreSrc[$rel]; Put (Join-Path $inst $rel) $coreSrc[$rel] }
  Put (Join-Path $srcPs 'bin\agentq-config.json') $cfgSrc; Put (Join-Path $inst 'bin\agentq-config.json') $cfgSrc
  Write-Manifest
  [IO.File]::WriteAllText($cfg, $cfgText)
  # the doctor's git-autosync check runs this fake in every case (section 13 covers fail/warn/missing)
  $env:AGENTQ_GIT_AUTOSYNC = $gaOk
}
# A worktree slot: <wt>\<repo>\<slot>\.git is a FILE naming the gitdir. Returns the gitdir.
function New-FakeSlot([string]$repoName, [string]$slot) {
  $sp = Join-Path $wt "$repoName\$slot"; $gd = Join-Path $tmp "gd\$repoName\$slot"
  [IO.Directory]::CreateDirectory($sp) | Out-Null; [IO.Directory]::CreateDirectory($gd) | Out-Null
  Put (Join-Path $sp '.git') "gitdir: $gd`n"
  $gd
}
function New-Lock([string]$gitDir, [double]$ageMin) { $l = Join-Path $gitDir 'index.lock'; [IO.File]::WriteAllText($l, ''); [IO.File]::SetLastWriteTimeUtc($l, (Ago $ageMin)); $l }
# node_modules\.pnpm\<entry>\node_modules\<name>; $state = ok | empty | nopkg | nodir
function New-StoreEntry([string]$slotPath, [string]$entry, [string]$pkgRel, [string]$state) {
  $nm = Join-Path $slotPath "node_modules\.pnpm\$entry\node_modules"
  [IO.Directory]::CreateDirectory($nm) | Out-Null
  if ($state -eq 'nodir') { return }
  $pd = Join-Path $nm $pkgRel; [IO.Directory]::CreateDirectory($pd) | Out-Null
  if ($state -eq 'ok') { Put (Join-Path $pd 'package.json') '{"name":"x"}' }
  if ($state -eq 'nopkg') { Put (Join-Path $pd 'index.js') '' }
}
# The fields a real lease has (New-Lease in agentq-v2.ps1) + the .hb heartbeat file.
function New-FakeLease([string]$slot, [int]$ownerPid, [double]$idleMin) {
  $sp = Join-Path $wt "repo\$slot"; [IO.Directory]::CreateDirectory($sp) | Out-Null
  $f = Join-Path $coord "leases\repo\$slot.json"
  Put $f ([ordered]@{ leaseId = "l-$slot"; repo = 'repo'; slot = $slot; role = 'task'; path = $sp; branch = ''; purpose = 'fixture lease'; session = 'sess-a'
      pid = $ownerPid; procStart = $null; created = (Ago ($idleMin + 5)).ToString('o'); host = 'test'; claims = @() } | ConvertTo-Json)
  [IO.File]::WriteAllText("$f.hb", ''); [IO.File]::SetLastWriteTimeUtc("$f.hb", (Ago $idleMin))
  $f
}
function New-FakeJob([string]$id, [hashtable]$fields) {
  $j = @{ id = $id; state = 'running'; pid = 0; label = 'fixture job'; command = 'pnpm test'; cwd = $tmp; log = (Join-Path $tmp 'none.log') }
  foreach ($k in $fields.Keys) { $j[$k] = $fields[$k] }
  $f = Join-Path $coord "jobs\$id.json"; Put $f ($j | ConvertTo-Json); $f
}
function New-FakeMark([string]$res, [double]$ageDays) {
  Put (Join-Path $coord ("marks\" + ($res -replace '[^A-Za-z0-9._-]', '_') + '.json')) ([ordered]@{ resource = $res; state = 'frozen'; reason = 'incident drill'; session = 'sess-a'; at = (Ago ($ageDays * 1440)).ToString('o') } | ConvertTo-Json)
}
# Everything under $dir: relative path + SHA256 + LastWriteTimeUtc ticks (directories by name).
function Get-TreeState([string]$dir) {
  @(Get-ChildItem -LiteralPath $dir -Recurse -Force | Sort-Object FullName | ForEach-Object {
      $rel = $_.FullName.Substring($dir.Length)
      if ($_.PSIsContainer) { "D $rel" } else { "F $rel $((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash) $($_.LastWriteTimeUtc.Ticks)" }
    })
}

# The doctor shells out to `git-autosync -Doctor`; point it at a FAKE (never the real scheduled task).
function New-FakeGitAutosync([string]$name, [string[]]$lines, [int]$exitCode) {
  $p = Join-Path $tmp "fake-ga\$name.ps1"
  [IO.Directory]::CreateDirectory((Split-Path -Parent $p)) | Out-Null
  # each line is a PowerShell single-quoted literal, so a line that is not valid syntax on its own
  # (e.g. "OK   snapshot fresh (newest verdict 3m ago)") still prints verbatim to stdout
  $body = @(foreach ($l in $lines) { "'" + ($l -replace "'", "''") + "'" })
  [IO.File]::WriteAllText($p, ((@($body) -join "`n") + "`nexit $exitCode`n"))
  $p
}
$gaOk = New-FakeGitAutosync 'ok' @('OK   snapshot fresh (newest verdict 3m ago)', 'OK   no ghost keys in the snapshot', 'DOCTOR: OK (0 warning(s))') 0
$gaFail = New-FakeGitAutosync 'fail' @('FAIL snapshot stale (newest verdict 430m ago > 15m) - ticks are not landing; try: schtasks /run /tn git-autosync', 'DOCTOR: 1 problem(s), 0 warning(s)') 3
$gaWarn = New-FakeGitAutosync 'warn' @('WARN ghost key(s): a (a full pass drops them)', 'DOCTOR: OK (1 warning(s))') 0

$deadPid = Get-DeadPid
$gitProc = $null
Push-Location $tmp
try {
  # ---- 1 clean state -----------------------------------------------------------------------
  Reset-State
  $o = AQ doctor -All
  Check '1 clean: exit 0' ($code -eq 0) $o
  Check '1 clean: last line counts' (@($o -split "`n")[-1] -eq 'doctor: 0 problem(s), 0 warning(s)') $o
  Check '1 clean: one ok line per check' ($o -match '(?m)^ok\s+stale-index-lock\s+0 slot\(s\) checked' -and $o -match '(?m)^ok\s+empty-package-store' -and $o -match '(?m)^ok\s+install-drift' -and $o -match '(?m)^ok\s+config-drift' -and $o -match '(?m)^ok\s+dead-owner' -and $o -match '(?m)^ok\s+dead-keeper' -and $o -match '(?m)^ok\s+marks' -and $o -match '(?m)^ok\s+state-size' -and $o -match '(?m)^ok\s+scheduled-tasks\s+skipped') $o
  Check '1 clean: no FAIL / warn line' ($o -notmatch '(?m)^(FAIL|warn)\b') $o

  # ---- 2 stale index.lock ------------------------------------------------------------------
  Reset-State
  $gd1 = New-FakeSlot 'repo' 'task-1'; $gd2 = New-FakeSlot 'repo' 'task-2'; $gd3 = New-FakeSlot 'repo' 'task-3'
  $null = New-Lock $gd1 10      # stale
  $null = New-Lock $gd2 0       # a git command that is running right now
  $r = DJ -All
  $rows = Rows $r 'stale-index-lock' 'fail'
  Check '2 lock aged 10 min reported' ($rows.Count -eq 1 -and $rows[0].subject -eq 'repo/task-1' -and $rows[0].detail -match 'index\.lock' -and $rows[0].hint -match 'lease') $raw
  Check '2 fresh lock not reported' (@($rows | Where-Object { $_.subject -eq 'repo/task-2' }).Count -eq 0) $raw
  Check '2 exit 1, 1 problem' ($code -eq 1 -and $r.problems -eq 1) $raw
  $o = AQ doctor -All
  Check '2 human: FAIL row + count + exit 1' ($code -eq 1 -and $o -match '(?m)^FAIL\s+stale-index-lock\s+repo/task-1' -and $o -match 'doctor: 1 problem\(s\), 0 warning\(s\)' -and $o -match '3 slot\(s\) checked') $o
  # an old lock while a git process works on that slot is not stale
  $null = New-Lock $gd3 10
  $psi = [Diagnostics.ProcessStartInfo]::new('git'); $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.WorkingDirectory = $tmp
  foreach ($a in 'hash-object', '--stdin', '--path', (Join-Path $wt 'repo\task-3\file.txt')) { $psi.ArgumentList.Add($a) }
  $gitProc = [Diagnostics.Process]::Start($psi)   # waits on stdin until killed
  Start-Sleep -Milliseconds 700
  $r = DJ -All
  $rows = Rows $r 'stale-index-lock' 'fail'
  Check '2 old lock + git process on the slot: not reported' (-not $gitProc.HasExited -and $rows.Count -eq 1 -and $rows[0].subject -eq 'repo/task-1') $raw
  try { $gitProc.Kill($true) } catch {}; $gitProc.WaitForExit(5000) | Out-Null; $gitProc = $null
  # task-2's lock is the fixture's "a live git command minted this moments ago" case, and the doctor's
  # bound is 60 s (DoctorLockAgeSec). On a loaded box the two doctor runs above can take longer than
  # that, task-2 ages into a THIRD row and this check fails for a reason it does not assert. Refresh it.
  $null = New-Lock $gd2 0
  $r = DJ -All
  Check '2 same lock once the git process is gone: reported' (@(Rows $r 'stale-index-lock' 'fail').Count -eq 2 -and $code -eq 1) $raw

  # ---- 3 empty package store -----------------------------------------------------------------
  Reset-State
  $null = New-FakeSlot 'repo' 'task-1'; $sp = Join-Path $wt 'repo\task-1'
  New-StoreEntry $sp '@scope+pkg@1.0.0_x' '@scope\pkg' 'ok'
  New-StoreEntry $sp 'plain@2.0.0' 'plain' 'ok'
  New-StoreEntry $sp 'under_score@1.3.0' 'under_score' 'ok'                     # '_' inside the NAME
  New-StoreEntry $sp '@scope+core@7.0.0_@types+node@20.0.0' '@scope\core' 'ok'  # '@' inside the peer suffix
  New-StoreEntry $sp 'hollow@4.5.0' 'hollow' 'empty'
  New-StoreEntry $sp '@scope+half@6.3.0_abc' '@scope\half' 'nopkg'
  [IO.Directory]::CreateDirectory((Join-Path $sp 'node_modules\.pnpm\node_modules\.bin')) | Out-Null
  [IO.Directory]::CreateDirectory((Join-Path $sp 'node_modules\.pnpm\.cache')) | Out-Null
  Put (Join-Path $sp 'node_modules\.pnpm\lock.yaml') 'lockfileVersion: 9'
  $r = DJ -All
  $rows = Rows $r 'empty-package-store' 'fail'
  $subjects = @($rows | ForEach-Object { $_.subject } | Sort-Object)
  Check '3 exactly the two broken entries' ($rows.Count -eq 2 -and ($subjects -join '|') -eq 'repo/task-1 @scope+half@6.3.0_abc|repo/task-1 hollow@4.5.0') $raw
  Check '3 detail names the package directory, hint the install' (@($rows | Where-Object { $_.detail -match 'no package\.json' -and $_.hint -match 'frozen install' }).Count -eq 2) $raw
  Check '3 exit 1, 2 problems' ($code -eq 1 -and $r.problems -eq 2) $raw
  # a missing package directory, and the cap of 20 rows per slot
  $null = New-FakeSlot 'repo' 'task-2'; $sp2 = Join-Path $wt 'repo\task-2'
  1..23 | ForEach-Object { New-StoreEntry $sp2 "gone$_@1.0.0" "gone$_" 'nodir' }
  $r = DJ -All
  $rows2 = @(Rows $r 'empty-package-store' 'fail' | Where-Object { $_.subject -like 'repo/task-2*' })
  Check '3 23 broken entries -> 20 rows + "+3 more"' ($rows2.Count -eq 21 -and @($rows2 | Where-Object { $_.detail -match '^\+3 more' }).Count -eq 1 -and @($rows2 | Where-Object { $_.detail -match 'package directory is missing' }).Count -eq 20) $raw
  # several slots: each finding carries its own slot and the exact package directory
  foreach ($n in 3, 4, 5) { $null = New-FakeSlot 'repo' "task-$n"; New-StoreEntry (Join-Path $wt "repo\task-$n") 'plain@2.0.0' 'plain' 'ok'; New-StoreEntry (Join-Path $wt "repo\task-$n") "void$n@1.0.0" "void$n" 'empty' }
  # entries that are not npm packages (no version, an old git entry) are skipped, not reported
  [IO.Directory]::CreateDirectory((Join-Path $wt 'repo\task-3\node_modules\.pnpm\noversion')) | Out-Null
  [IO.Directory]::CreateDirectory((Join-Path $wt 'repo\task-3\node_modules\.pnpm\host+user+thing@abcdef')) | Out-Null
  $r = DJ -All
  $all = Rows $r 'empty-package-store' 'fail'
  $want = Join-Path $wt 'repo\task-4\node_modules\.pnpm\void4@1.0.0\node_modules\void4'
  Check '3 five slots: 2 + 21 + 3 rows, exit 1' ($all.Count -eq 26 -and $code -eq 1 -and $r.problems -eq 26) $raw
  Check '3 row names slot, entry and the exact package directory' (@($all | Where-Object { $_.subject -eq 'repo/task-4 void4@1.0.0' -and $_.detail -eq "package directory has no package.json: $want" }).Count -eq 1) $raw
  Check '3 entries that are not npm packages are skipped' (@($all | Where-Object { $_.subject -match 'noversion|host\+user' }).Count -eq 0 -and @($r.rows | Where-Object { $_.check -eq 'empty-package-store' -and $_.kind -eq 'summary' -and $_.detail -match '^35 package entries in 5 slot' }).Count -eq 1) $raw

  # ---- 3b a package behind a link this process may not traverse (2026-12-25, ADR 0024 section 4) ------------------
  # pnpm links packages; an agent's restricted token may not traverse such a link (os error 448, Windows
  # RedirectionGuard), and File.Exists then answers "missing" for an INTACT package (measured on the live fleet: 1 of
  # 33 findings, plus a whole store the process could not list and counted as "no store"). Here an intact package sits
  # behind a real junction next to a really broken entry. In a restricted process (this host's agents) the junction is
  # untraversable, so the entry must read NOT JUDGED (one warning); in an unrestricted one it is read and fine. In
  # neither is it a broken entry.
  Reset-State
  $null = New-FakeSlot 'repo' 'task-1'; $sp = Join-Path $wt 'repo\task-1'
  New-StoreEntry $sp 'hollow@4.5.0' 'hollow' 'empty'
  $tgt = Join-Path $tmp 'linked-target'; Put (Join-Path $tgt 'package.json') '{"name":"linked"}'
  $lnm = Join-Path $sp 'node_modules\.pnpm\linked@1.0.0\node_modules'; [IO.Directory]::CreateDirectory($lnm) | Out-Null
  $lnk = Join-Path $lnm 'linked'
  New-Item -ItemType Junction -Path $lnk -Target $tgt | Out-Null
  $blockedHere = try { $null = [IO.Directory]::GetFiles($lnk); $false } catch { "$($_.Exception.InnerException.Message) $($_.Exception.Message)" -match 'untrusted mount point' }
  $r = DJ -All
  $f3b = Rows $r 'empty-package-store' 'fail'
  Check '3b an intact package behind a link is never reported broken' (@($f3b | Where-Object { $_.subject -match 'linked@' }).Count -eq 0) $raw
  Check '3b the really broken entry still fails, and only it' (@($f3b | Where-Object { $_.subject -eq 'repo/task-1 hollow@4.5.0' }).Count -eq 1 -and $r.problems -eq 1) $raw
  if ($blockedHere) {
    $w3b = Rows $r 'empty-package-store' 'warn'
    Check '3b (restricted process) the entry is NOT JUDGED (os error 448): one warning naming the count' ($w3b.Count -eq 1 -and $w3b[0].detail -match 'os error 448' -and $w3b[0].detail -match '^1 package entr') $raw
  } else {
    Check '3b (unrestricted process) the link is read: no warning' (@(Rows $r 'empty-package-store' 'warn').Count -eq 0) $raw
  }
  Remove-Item -LiteralPath $lnk -Force   # the junction itself, never its target

  # ---- 4 install drift + config drift ----------------------------------------------------------
  Reset-State
  # 4a hand edit of an installed file (manifest hash no longer matches); source unknown
  Put (Join-Path $inst 'bin\agentq-install.json') ((Get-Content (Join-Path $inst 'bin\agentq-install.json') -Raw | ConvertFrom-Json | ForEach-Object { $_.src = ''; $_ }) | ConvertTo-Json)
  Put (Join-Path $inst 'bin\agentq-v2.ps1') "# core B, edited by hand`n"
  $r = DJ -All
  $rows = Rows $r 'install-drift' 'fail'
  Check '4a manifest mismatch -> fail' ($rows.Count -eq 1 -and $rows[0].subject -eq 'bin\agentq-v2.ps1' -and $rows[0].detail -match 'changed after install' -and $code -eq 1) $raw
  Check '4a manifest present: no "source unknown" warning' ($r.warnings -eq 0) $raw
  Remove-Item (Join-Path $inst 'hooks\run-build.ps1')
  $r = DJ -All
  Check '4a file listed in the manifest but gone -> fail' (@(Rows $r 'install-drift' 'fail' | Where-Object { $_.subject -eq 'hooks\run-build.ps1' -and $_.detail -match 'missing' }).Count -eq 1 -and $r.problems -eq 2) $raw
  # 4b the source checkout moved on: one core file differs -> warn, exit 0
  Reset-State
  Put (Join-Path $srcPs 'bin\agentq.ps1') "# core A, newer in the checkout`n"
  $r = DJ -All -Src $srcPs
  $rows = Rows $r 'install-drift' 'warn'
  Check '4b -Src with a differing core file -> warn' ($rows.Count -eq 1 -and $rows[0].subject -eq 'bin\agentq.ps1' -and $rows[0].detail -match 'differs from the source checkout') $raw
  Check '4b warning only: exit 0' ($code -eq 0 -and $r.problems -eq 0 -and $r.warnings -eq 1) $raw
  # 4c config: a new key only in the source -> warn naming it; a different value -> local override, no warning
  Reset-State
  Put (Join-Path $srcPs 'bin\agentq-config.json') '{"machineCap":2,"journalRotateMB":64,"pinned":{"alpha":["one"]},"newKnob":{"a":1}}'
  Put (Join-Path $inst 'bin\agentq-config.json') '{"journalRotateMB":64,"machineCap":4,"pinned":{"alpha":["one"]},"localOnly":true}'
  $r = DJ -All -Src $srcPs
  $rows = Rows $r 'config-drift' 'warn'
  Check '4c new source key -> warn naming the key' ($rows.Count -eq 1 -and $rows[0].subject -eq 'newKnob' -and $rows[0].detail -match 'new key not installed') $raw
  $info = Rows $r 'config-drift' 'ok'
  Check '4c different value -> ONE local-override row' (@($info | Where-Object { $_.subject -eq 'local override' -and $_.detail -eq 'machineCap' }).Count -eq 1) $raw
  Check '4c key only in the installed copy -> one info row' (@($info | Where-Object { $_.subject -eq 'only in the installed copy' -and $_.detail -eq 'localOnly' }).Count -eq 1) $raw
  Check '4c config edited after install is not a problem: exit 0, 1 warning' ($code -eq 0 -and $r.problems -eq 0 -and $r.warnings -eq 1) $raw
  # same keys in another order, nested objects equal -> nothing
  Put (Join-Path $srcPs 'bin\agentq-config.json') '{"pinned":{"alpha":["one"]},"machineCap":2,"journalRotateMB":64}'
  Put (Join-Path $inst 'bin\agentq-config.json') $cfgSrc
  $r = DJ -All -Src $srcPs
  Check '4c key order alone is not drift' ($code -eq 0 -and $r.warnings -eq 0 -and @(Rows $r 'config-drift' 'ok').Count -eq 0) $raw
  # 4d neither a source nor a manifest
  Reset-State
  Remove-Item (Join-Path $inst 'bin\agentq-install.json')
  $r = DJ -All
  $rows = Rows $r 'install-drift' 'warn'
  Check '4d no source, no manifest -> one warn' ($rows.Count -eq 1 -and $rows[0].detail -match 'source checkout unknown: pass -Src' -and $code -eq 0 -and $r.warnings -eq 1) $raw

  # ---- 5 lease with a dead owner ---------------------------------------------------------------
  Reset-State
  $lf = New-FakeLease 'task-2' $deadPid 45
  $r = DJ -All
  $rows = Rows $r 'dead-owner' 'warn'
  Check '5 dead owner idle 45 min -> warn' ($rows.Count -eq 1 -and $rows[0].subject -eq 'repo/task-2' -and $rows[0].detail -match 'owner process gone' -and $rows[0].detail -match 'idle 45 min' -and $rows[0].detail -match 'sess-a' -and $rows[0].detail -match 'fixture lease') $raw
  Check '5 warning only: exit 0' ($code -eq 0 -and $r.problems -eq 0 -and $r.warnings -eq 1) $raw
  [IO.File]::WriteAllText("$lf.chat", '')
  $r = DJ -All
  Check '5 fresh .chat file -> not a warning' ($r.warnings -eq 0 -and $code -eq 0 -and @(Rows $r 'dead-owner' 'ok' | Where-Object { $_.detail -match 'kept alive by a chat' }).Count -eq 1) $raw
  [IO.File]::SetLastWriteTimeUtc("$lf.chat", (Ago 40))
  $r = DJ -All
  Check '5 .chat file 40 min old -> warn again' (@(Rows $r 'dead-owner' 'warn').Count -eq 1) $raw
  Remove-Item "$lf.chat"
  $null = New-FakeLease 'task-2' $deadPid 10
  $r = DJ -All
  Check '5 dead owner idle 10 min -> no row' ($r.warnings -eq 0 -and @(Rows $r 'dead-owner' 'warn').Count -eq 0) $raw
  $null = New-FakeLease 'task-2' $PID 45
  $r = DJ -All
  Check '5 live owner idle 45 min -> no row' ($r.warnings -eq 0 -and @(Rows $r 'dead-owner' 'warn').Count -eq 0) $raw

  # ---- 6 job registry ----------------------------------------------------------------------------
  Reset-State
  $jf = New-FakeJob '20260101-000000-dead' @{ pid = $deadPid; label = 'nightly gate' }
  $null = New-FakeJob '20260101-000001-live' @{ pid = $PID }
  $null = New-FakeJob '20260101-000002-done' @{ pid = $deadPid; state = 'done' }
  $r = DJ -All
  $rows = Rows $r 'dead-keeper' 'fail'
  Check '6 running job with a dead pid -> fail' ($rows.Count -eq 1 -and $rows[0].subject -eq '20260101-000000-dead' -and $rows[0].detail -match 'marked running but its process is gone' -and $rows[0].detail -match 'nightly gate') $raw
  Check '6 exit 1, 1 problem' ($code -eq 1 -and $r.problems -eq 1) $raw
  # a recycled pid (alive, but another start time) is a dead job too
  $null = New-FakeJob '20260101-000003-recycled' @{ pid = $PID; pidStart = 1 }
  $r = DJ -All
  Check '6 live pid with another start time -> fail' (@(Rows $r 'dead-keeper' 'fail' | Where-Object { $_.subject -eq '20260101-000003-recycled' }).Count -eq 1 -and $r.problems -eq 2) $raw
  # job files older than 3 days are not read
  Get-ChildItem (Join-Path $coord 'jobs') -Filter '*.json' | ForEach-Object { [IO.File]::SetLastWriteTimeUtc($_.FullName, (Ago (4 * 1440))) }
  $r = DJ -All
  Check '6 job files older than 3 days are ignored' ($code -eq 0 -and $r.problems -eq 0) $raw
  # 6b a live keeper for a slot nobody leases
  Reset-State
  $null = New-FakeJob '20260101-000004-keep' @{ pid = $PID; label = 'slot keeper'; command = 'pwsh -File keeper.ps1'; cwd = (Join-Path $wt 'repo\task-3') }
  $null = New-FakeJob '20260101-000005-work' @{ pid = $PID; label = 'unit tests'; cwd = (Join-Path $wt 'repo\task-3') }
  $r = DJ -All
  $rows = Rows $r 'dead-keeper' 'warn'
  Check '6b keeper for an unleased slot -> warn with the pid' ($rows.Count -eq 1 -and $rows[0].subject -eq '20260101-000004-keep' -and $rows[0].detail -match 'no longer leased' -and $rows[0].detail -match "pid $PID" -and $code -eq 0) $raw
  $null = New-FakeLease 'task-3' $PID 1
  $r = DJ -All
  Check '6b the same keeper while the slot is leased -> no row' (@(Rows $r 'dead-keeper' 'warn').Count -eq 0 -and $r.warnings -eq 0) $raw

  # ---- 7 marks -----------------------------------------------------------------------------------
  Reset-State
  New-FakeMark 'deploy:repo:api' 8
  New-FakeMark 'build:repo' 1
  $r = DJ -All
  $rows = Rows $r 'marks' 'warn'
  Check '7 mark older than 7 days -> warn' ($rows.Count -eq 1 -and $rows[0].subject -eq 'deploy:repo:api' -and $rows[0].detail -match 'forgotten freeze\?' -and $rows[0].detail -match 'incident drill') $raw
  Check '7 warning only: exit 0' ($code -eq 0 -and $r.problems -eq 0 -and $r.warnings -eq 1) $raw

  # ---- 8 + 9 -Json equals the human report; nothing is written -----------------------------------
  Reset-State
  $gd1 = New-FakeSlot 'repo' 'task-1'; $null = New-Lock $gd1 10
  New-StoreEntry (Join-Path $wt 'repo\task-1') 'hollow@4.5.0' 'hollow' 'empty'
  $null = New-FakeLease 'task-2' $deadPid 45
  $null = New-FakeJob '20260101-000000-dead' @{ pid = $deadPid }
  New-FakeMark 'deploy:repo:api' 8
  Put (Join-Path $srcPs 'bin\agentq.ps1') "# core A, newer in the checkout`n"
  Put (Join-Path $coord 'journal.jsonl') "{`"event`":`"note`"}`n"
  Put (Join-Path $coord 'notices\other-session.jsonl') "{}`n"
  $before = Get-TreeState $tmp
  $r = DJ -All
  $jsonCode = $code
  $o = AQ doctor -All
  $after = Get-TreeState $tmp
  Check '8 -Json parses: rows + at + scope + exit' ($null -ne $r -and @($r.rows).Count -gt 0 -and "$($r.at)" -ne '' -and $null -ne $r.scope -and $null -ne $r.exit) $raw
  Check '8 -Json has the frozen top-level keys' (($r.PSObject.Properties.Name -join ',') -eq 'at,scope,rows,problems,warnings,exit') $raw
  Check '8 -Json scope carries the scope summary' ($null -ne $r.scope.slots -and "$($r.scope.text)" -ne '') $raw
  Check '8 -Json counts = its rows' ($r.problems -eq @($r.rows | Where-Object status -eq 'fail').Count -and $r.warnings -eq @($r.rows | Where-Object status -eq 'warn').Count -and $r.problems -eq 3 -and $r.warnings -eq 3) $raw
  Check '8 human report has the same counts and exit code' ($o -match "doctor: $($r.problems) problem\(s\), $($r.warnings) warning\(s\)" -and $code -eq 1 -and $jsonCode -eq 1) $o
  Check '8 every row has the six fields' (@($r.rows | Where-Object { @($_.PSObject.Properties.Name) -join ',' -ne 'check,status,kind,subject,detail,hint' }).Count -eq 0) $raw
  $diff = @(Compare-Object $before $after)
  Check '9 read-only: no file or folder changed (path + SHA256 + mtime)' ($before.Count -gt 20 -and $diff.Count -eq 0) (($diff | Select-Object -First 5 | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join ' ; ')
  Check '9 the stale lock and the broken entry are still there' ((Test-Path (Join-Path $gd1 'index.lock')) -and (Test-Path (Join-Path $wt 'repo\task-1\node_modules\.pnpm\hollow@4.5.0'))) ''

  # ---- 10 scope: current repo vs -All --------------------------------------------------------------
  Reset-State
  $alpha = Join-Path $tmp 'alpha'
  if (-not (Test-Path $alpha)) { git init -q -b main $alpha }
  $ga = New-FakeSlot 'alpha' 'task-1'; $null = New-Lock $ga 10
  $gb = New-FakeSlot 'beta' 'task-1'; $null = New-Lock $gb 10
  $r = DJ -Repo $alpha
  $rows = Rows $r 'stale-index-lock' 'fail'
  Check '10 -Repo: only that repo''s slots' ($rows.Count -eq 1 -and $rows[0].subject -eq 'alpha/task-1' -and $code -eq 1) $raw
  $r = DJ -All -Repo $alpha
  Check '10 -All: every repo' (@(Rows $r 'stale-index-lock' 'fail').Count -eq 2) $raw
  if (-not (git -C $tmp rev-parse --show-toplevel 2>$null)) {
    $r = DJ
    Check '10 outside a repo, no -All: behaves as -All' (@(Rows $r 'stale-index-lock' 'fail').Count -eq 2) $raw
  } else { Write-Host 'SKIP 10 outside a repo (the temp dir is inside a git repo)' }

  # ---- 11 state size ---------------------------------------------------------------------------------
  Reset-State
  1..301 | ForEach-Object { Put (Join-Path $coord "notices\n-$_.txt") '' }
  1..101 | ForEach-Object { [IO.Directory]::CreateDirectory((Join-Path $coord "queues\build_r$_")) | Out-Null }
  Put (Join-Path $coord 'queues\build_r1\adaptive.json') '{}'           # not a ticket: the folder still counts as empty
  Put (Join-Path $coord 'queues\build_busy\0001.json') '{"id":"t"}'     # a ticket: not empty
  [IO.File]::WriteAllText($cfg, '{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"minFreeCommitGB":0,"journalRotateMB":0.001}')
  Put (Join-Path $coord 'journal.jsonl') ('x' * 4096)
  $r = DJ -All
  $rows = Rows $r 'state-size' 'warn'
  Check '11 notices > 300 -> warn, hint agentq prune' (@($rows | Where-Object { $_.subject -eq 'notices' -and $_.detail -match '^301 files' -and $_.hint -match 'agentq prune' }).Count -eq 1) $raw
  Check '11 queue folders without a ticket > 100 -> warn' (@($rows | Where-Object { $_.subject -eq 'queues' -and $_.detail -match '^101 of 102' }).Count -eq 1) $raw
  Check '11 journal over 1.5x journalRotateMB -> warn' (@($rows | Where-Object { $_.subject -eq 'journal' }).Count -eq 1) $raw
  Check '11 warnings only: exit 0' ($code -eq 0 -and $r.problems -eq 0 -and $r.warnings -eq 3) $raw

  # ---- 12 a check that throws does not stop the others ---------------------------------------------
  Reset-State
  New-FakeMark 'deploy:repo:api' 8
  $gd1 = New-FakeSlot 'repo' 'task-1'; $null = New-Lock $gd1 10
  $env:AGENTQ_DOCTOR_FAULT = 'stale-index-lock'
  $r = DJ -All
  Remove-Item Env:AGENTQ_DOCTOR_FAULT
  $crash = Rows $r 'stale-index-lock' 'warn'
  Check '12 crashed check -> one warn row "check crashed"' ($crash.Count -eq 1 -and $crash[0].detail -match '^check crashed: ') $raw
  Check '12 the other checks still ran' (@(Rows $r 'marks' 'warn').Count -eq 1 -and $code -eq 0) $raw
  # The invariant, stated the way it cannot go stale: EVERY registered check produced at least one row
  # (a crashed check produces its crash row, a skipped one its "skipped (...)" summary; a check that
  # reports NOTHING is the defect this catches - chat-hint did exactly that from a fresh state until
  # 2026-12-18). The list comes from the tool itself, not from a constant.
  $registered = @(Get-RegisteredChecks)
  $reported = @($r.rows | ForEach-Object { $_.check } | Sort-Object -Unique)
  $missing = @($registered | Where-Object { $reported -notcontains $_ })
  Check '12b every registered check reported at least one row' ($registered.Count -ge 10 -and $missing.Count -eq 0) "registered=$($registered.Count) reported=$($reported.Count) missing: $($missing -join ', ')"

  # ---- 13 git-autosync health folded into the doctor ------------------------------------------------
  # The doctor does NOT re-implement git-autosync's checks: it runs the tool with -Doctor and folds the
  # verdict in. A fake stands in for the tool, so nothing here touches the real scheduled task.
  Reset-State
  $r = DJ -All
  Check '13a tool OK: no fail/warn rows, exit 0, 0 problems/warnings' (@(Rows $r 'git-autosync' 'fail').Count -eq 0 -and @(Rows $r 'git-autosync' 'warn').Count -eq 0 -and $code -eq 0 -and $r.problems -eq 0 -and $r.warnings -eq 0) $raw
  Check '13a the tool''s OK lines are printed as info rows' (@($r.rows | Where-Object { $_.check -eq 'git-autosync' -and $_.kind -eq 'info' }).Count -eq 2) $raw
  $o = AQ doctor -All
  Check '13a human: ok line + the tool summary' ($code -eq 0 -and $o -match '(?m)^ok\s+git-autosync\s+DOCTOR: OK' -and $o -match '(?m)^info\s+git-autosync\b') $o

  # 13b a FAIL from the tool makes the doctor report the problem and exit non-zero
  $env:AGENTQ_GIT_AUTOSYNC = $gaFail
  $r = DJ -All
  $rows = Rows $r 'git-autosync' 'fail'
  Check '13b FAIL from the tool -> a fail row naming the problem' ($rows.Count -eq 1 -and $rows[0].detail -match 'snapshot stale' -and $rows[0].hint -match 'run it by hand') $raw
  Check '13b FAIL -> exit non-zero, counts 1 problem' ($code -eq 1 -and $r.problems -eq 1 -and $r.warnings -eq 0) $raw
  $o = AQ doctor -All
  Check '13b human: FAIL line under git-autosync, exit 1' ($code -eq 1 -and $o -match '(?m)^FAIL\s+git-autosync\s+snapshot stale' -and $o -match 'doctor: 1 problem\(s\), 0 warning\(s\)') $o

  # 13c a WARN is counted as a warning; the exit stays 0
  $env:AGENTQ_GIT_AUTOSYNC = $gaWarn
  $r = DJ -All
  Check '13c WARN from the tool -> a warn row, warning counted, exit 0' (@(Rows $r 'git-autosync' 'warn').Count -eq 1 -and $r.problems -eq 0 -and $r.warnings -eq 1 -and $code -eq 0) $raw

  # 13d a missing tool is a WARNING (never a FAIL, never a crash)
  $env:AGENTQ_GIT_AUTOSYNC = (Join-Path $tmp 'nope\git-autosync.ps1')
  $r = DJ -All
  $rows = Rows $r 'git-autosync' 'warn'
  Check '13d missing tool -> one warn "(git-autosync not installed)", exit 0' ($rows.Count -eq 1 -and $rows[0].detail -match 'git-autosync not installed' -and $r.problems -eq 0 -and $r.warnings -eq 1 -and $code -eq 0) $raw
  $env:AGENTQ_GIT_AUTOSYNC = $gaOk

  # ---- 14 daemons: the health records agentq-sync writes are folded into the doctor ------------------
  Reset-State
  Put (Join-Path $coord 'daemons\git-autosync.json') ([ordered]@{ name = 'git-autosync'; at = (Ago 5).ToString('o'); verdict = 'warn'; okCount = 2; warnCount = 1; failCount = 0; lines = @('WARN x'); failStreak = 0; history = @() } | ConvertTo-Json)
  Put (Join-Path $coord 'daemons\other.json') ([ordered]@{ name = 'other'; at = (Ago 5).ToString('o'); verdict = 'fail'; okCount = 0; warnCount = 0; failCount = 1; lines = @('FAIL boom'); failStreak = 3; history = @() } | ConvertTo-Json)
  $r = DJ -All
  Check '14 daemon warn -> one warn row' (@(Rows $r 'daemons' 'warn' | Where-Object { $_.subject -eq 'git-autosync' -and $_.detail -match 'verdict warn' }).Count -eq 1) $raw
  Check '14 daemon fail -> fail row with the FAIL line + streak' (@(Rows $r 'daemons' 'fail' | Where-Object { $_.subject -eq 'other' -and $_.detail -match 'boom' -and $_.detail -match '3 consecutive' }).Count -eq 1) $raw
  Check '14 fail daemon -> exit 1, 1 problem, 1 warning' ($code -eq 1 -and $r.problems -eq 1 -and $r.warnings -eq 1) $raw
  Check '14 summary counts the records' (@($r.rows | Where-Object { $_.check -eq 'daemons' -and $_.kind -eq 'summary' -and $_.detail -match '^2 daemon record' }).Count -eq 1) $raw
  Reset-State
  Put (Join-Path $coord 'daemons\git-autosync.json') ([ordered]@{ name = 'git-autosync'; at = (Ago 5).ToString('o'); verdict = 'ok'; okCount = 3; warnCount = 0; failCount = 0; lines = @('OK x'); failStreak = 0; history = @() } | ConvertTo-Json)
  $r = DJ -All
  Check '14 all-ok daemons -> no row, exit 0' (@(Rows $r 'daemons' 'fail').Count -eq 0 -and @(Rows $r 'daemons' 'warn').Count -eq 0 -and $code -eq 0) $raw

  # ---- 15 machine-memory: the check must never SILENTLY vanish --------------------------------------
  # It did: Get-MachineMemory threw under StrictMode (an undeclared $script:MmFloors that the doctor
  # swallowed) so no row was emitted and no check noticed, while `agentq run` died with the same
  # exception. The free-RAM/commit floors are a property of the MACHINE, not of this fixture, so the
  # suite switches the check off (AGENTQ_DOCTOR_NO_MEMORY) and then proves that with the switch off a
  # row is produced again - pass or warn, never absent. That absence was the bug.
  Reset-State
  $env:AGENTQ_DOCTOR_NO_MEMORY = '1'
  $r = DJ -All
  Check '15 NO_MEMORY=1 -> one skipped summary, no finding row' (@(Rows $r 'machine-memory' 'warn').Count -eq 0 -and @(Rows $r 'machine-memory' 'fail').Count -eq 0 -and @($r.rows | Where-Object { $_.check -eq 'machine-memory' -and $_.kind -eq 'summary' -and $_.detail -match 'AGENTQ_DOCTOR_NO_MEMORY=1' }).Count -eq 1) $raw
  $env:AGENTQ_DOCTOR_NO_MEMORY = '0'
  $r = DJ -All
  Check '15 switch off -> the machine-memory row comes back (pass or warn, never absent)' (@($r.rows | Where-Object { $_.check -eq 'machine-memory' -and $_.kind -eq 'finding' }).Count -eq 1) $raw
  $env:AGENTQ_DOCTOR_NO_MEMORY = '1'

  # ---- 16 install-proof + stale-install: is the installed agentq really the repo's? -----------------
  # Every earlier case ran with AGENTQ_DOCTOR_NO_STALE=1 (the fixture manifest records no commit and has
  # no origin/main to compare), so this is the one place both checks run for real. Everything happens in
  # a temp install dir and a temp git repo - NEVER the live ~/.copilot and NEVER this checkout.
  Reset-State
  $env:AGENTQ_DOCTOR_NO_STALE = '0'
  $env:AGENTQ_INSTALL_DIR = $inst
  # 16a: no manifest at all -> a warning ("cannot prove"), never an "ok"
  Remove-Item (Join-Path $inst 'bin\agentq-install.json')
  $r = DJ -All
  $w = Rows $r 'install-proof' 'warn'
  Check '16a no manifest -> warn "cannot prove", exit 0' ($w.Count -eq 1 -and $w[0].detail -match 'cannot prove' -and $w[0].detail -match 'no manifest' -and $code -eq 0) $raw
  # 16b: a recorded hash that no longer matches, and a recorded file that is gone
  Reset-State
  $mf = Join-Path $inst 'bin\agentq-install.json'
  $m = Get-Content $mf -Raw | ConvertFrom-Json
  $m.files.'bin\agentq.ps1' = ('0' * 64)
  [IO.File]::WriteAllText($mf, ($m | ConvertTo-Json -Depth 4))
  Remove-Item (Join-Path $inst 'hooks\run-build.ps1')
  $r = DJ -All
  $f = Rows $r 'install-proof' 'fail'
  Check '16b drifted hash -> fail naming the file' (@($f | Where-Object { $_.subject -eq 'bin\agentq.ps1' -and $_.detail -match 'differs from the recorded hash' }).Count -eq 1) $raw
  Check '16b recorded file missing -> fail naming the file' (@($f | Where-Object { $_.subject -eq 'hooks\run-build.ps1' -and $_.detail -match 'NOT installed' }).Count -eq 1) $raw
  Check '16b two findings -> exit 1' ($f.Count -eq 2 -and $code -eq 1) $raw
  # 16c: a consistent manifest -> the proof row is ok and nothing else is emitted
  Reset-State
  $r = DJ -All
  Check '16c consistent manifest -> no install-proof finding' (@(Rows $r 'install-proof' 'fail').Count -eq 0 -and @(Rows $r 'install-proof' 'warn').Count -eq 0) $raw
  Check '16c proof summary counts the recorded files' (@($r.rows | Where-Object { $_.check -eq 'install-proof' -and $_.kind -eq 'summary' -and $_.detail -match 'recorded file\(s\) verified' }).Count -eq 1) $raw
  # 16d: a real checkout with origin/main AHEAD of the commit the manifest records -> a real count
  $gitRepo = Join-Path $tmp 'agqco'
  if (-not (Test-Path (Join-Path $gitRepo '.git'))) {
    git init -q -b main $gitRepo > $null 2>&1
    git -C $gitRepo config user.email 'doctor@test' > $null 2>&1; git -C $gitRepo config user.name 'doctor' > $null 2>&1
  }
  $gitPs = Join-Path $gitRepo 'ps'; [IO.Directory]::CreateDirectory($gitPs) | Out-Null
  foreach ($v in 'one', 'two', 'three') { Put (Join-Path $gitPs 'f.txt') $v; git -C $gitRepo add -A > $null 2>&1; git -C $gitRepo commit -q -m $v > $null 2>&1; if ($v -eq 'one') { $sha1 = (git -C $gitRepo rev-parse HEAD).Trim() }; if ($v -eq 'three') { $sha3 = (git -C $gitRepo rev-parse HEAD).Trim() } }
  git -C $gitRepo update-ref refs/remotes/origin/main $sha3 > $null 2>&1
  $inst2 = Join-Path $tmp 'inst2'
  [IO.Directory]::CreateDirectory((Join-Path $inst2 'bin')) | Out-Null
  [IO.File]::WriteAllText((Join-Path $inst2 'bin\agentq.ps1'), "# live A`n")
  $h2 = Sha (Join-Path $inst2 'bin\agentq.ps1')
  $mkManifest = { param($sha) Put (Join-Path $inst2 'bin\agentq-install.json') ([ordered]@{ src = $gitPs; sha = $sha; dirty = $false; at = [DateTime]::UtcNow.ToString('o'); files = [ordered]@{ 'bin\agentq.ps1' = $h2 } } | ConvertTo-Json) }
  & $mkManifest $sha1
  $env:AGENTQ_INSTALL_DIR = $inst2
  $r = DJ -All -Src $gitPs
  Check '16d installed 2 commits behind origin/main -> warn with the number' (@(Rows $r 'stale-install' 'warn' | Where-Object { $_.subject -eq 'installed' -and $_.detail -match ' 2 commit\(s\) behind origin/main' }).Count -eq 1 -and $code -eq 0) $raw
  Check '16d the consistent temp manifest still proves ok' (@(Rows $r 'install-proof' 'fail').Count -eq 0 -and @(Rows $r 'install-proof' 'warn').Count -eq 0) $raw
  Check '16d the source checkout at origin/main -> no source warn' (@(Rows $r 'stale-install' 'warn' | Where-Object { $_.subject -eq 'source' }).Count -eq 0) $raw
  # 16e: the SOURCE checkout itself sits behind origin/main (the case that hides a fix)
  git -C $gitRepo checkout -q $sha1 > $null 2>&1
  $r = DJ -All -Src $gitPs
  Check '16e source checkout behind origin/main -> warn on source' (@(Rows $r 'stale-install' 'warn' | Where-Object { $_.subject -eq 'source' -and $_.detail -match ' 2 commit\(s\) behind' -and $_.detail -match 'stale code' }).Count -eq 1) $raw
  # 16f: the manifest records a commit the repo does not know (rebased away / never fetched) -> warn, no crash
  git -C $gitRepo checkout -q main > $null 2>&1
  & $mkManifest ('0' * 40)
  $r = DJ -All -Src $gitPs
  Check '16f recorded sha unknown locally -> warn, not a crash' (@(Rows $r 'stale-install' 'warn' | Where-Object { $_.subject -eq 'installed' -and $_.detail -match 'not present in' }).Count -eq 1 -and $code -eq 0) $raw
  # 16g: no origin/main known locally -> said plainly, never treated as up to date
  $gitRepo2 = Join-Path $tmp 'agqco2'
  if (-not (Test-Path (Join-Path $gitRepo2 '.git'))) {
    git init -q -b main $gitRepo2 > $null 2>&1
    git -C $gitRepo2 config user.email 't@t' > $null 2>&1; git -C $gitRepo2 config user.name 't' > $null 2>&1
    [IO.Directory]::CreateDirectory((Join-Path $gitRepo2 'ps')) | Out-Null
    Put (Join-Path $gitRepo2 'ps\f.txt') 'x'; git -C $gitRepo2 add -A > $null 2>&1; git -C $gitRepo2 commit -q -m x > $null 2>&1
  }
  $r = DJ -All -Src (Join-Path $gitRepo2 'ps')
  Check '16g origin/main absent -> an ok row saying so, no warn' (@($r.rows | Where-Object { $_.check -eq 'stale-install' -and $_.detail -match 'no origin/main known locally' }).Count -eq 1 -and @(Rows $r 'stale-install' 'warn').Count -eq 0 -and $code -eq 0) $raw
  # ---- 17 cloud-lanes: a repo that declares devcloud lanes must be reachable in the cloud ------------
  # The promise in .devcloud/profile.json is kept in two places: the repo's lanes and agentq's own
  # cloudWorkspaces mapping (+ a cloudRegistry entry for the workspace). Without the mapping `-Where
  # cloud` throws and the work quietly stays on the workstation, which is the exact failure the owner
  # keeps hitting (2026-11-25: the 15 frontier repos each needed a mapping). Roots come from config
  # `repoRoots`; without that key the check falls back to the worktree root's parent.
  Reset-State
  $env:AGENTQ_INSTALL_DIR = $inst
  $root = Join-Path $tmp 'repo-root'
  Put (Join-Path $root 'alpha\.devcloud\profile.json') '{"v":1,"repo":"alpha","lanes":{"gate":{}}}'
  Put (Join-Path $root 'beta\.devcloud\profile.json') '{"v":1,"repo":"beta","lanes":{"gate":{}}}'
  Put (Join-Path $root 'gamma\.devcloud\profile.json') '{"v":1,"repo":"gamma","lanes":{"gate":{}}}'
  # a nested workspace (E:\gh\frontiers\<repo>): the profile sits one level deeper, two git repos mark
  # the container, and the check must still find it
  Put (Join-Path $root 'ws\delta\.devcloud\profile.json') '{"v":1,"repo":"delta","lanes":{"gate":{},"image":{}}}'
  foreach ($n in 'one', 'two') { Put (Join-Path $root "ws\$n\.git") "gitdir: nowhere`n" }
  $cfgCloud = [ordered]@{ taskSlotsPerRepo = 3; taskSlotsMachine = 5; leaseIdleMin = 120; minFreeCommitGB = 0
    repoRoots = @($root)
    cloudWorkspaces = [ordered]@{ alpha = 'wsA'; gamma = 'wsZ' }
    cloudRegistry = [ordered]@{ wsA = [ordered]@{ project = 'p'; zone = 'z' } } } | ConvertTo-Json
  [IO.File]::WriteAllText($cfg, $cfgCloud)
  $r = DJ -All -Src $srcPs
  Check '17a mapped to a registered workspace -> no warn' (@(Rows $r 'cloud-lanes' 'warn' | Where-Object { $_.subject -eq 'alpha' }).Count -eq 0) $raw
  Check '17b declares lanes but is unmapped -> warn naming the repo, exit still 0' (@(Rows $r 'cloud-lanes' 'warn' | Where-Object { $_.subject -eq 'beta' -and $_.detail -match 'stays LOCAL' }).Count -eq 1 -and $code -eq 0) $raw
  # The finding text is "mapped to workspace(s) 'wsZ' none of which has a cloudRegistry entry (project +
  # zone)": the old pattern 'no cloudRegistry entry' is NOT a substring of it, so this case was red on
  # every run (CI, 2026-12-18) while the tool behaved exactly as intended.
  Check '17c mapped to a workspace with no cloudRegistry entry -> warn' (@(Rows $r 'cloud-lanes' 'warn' | Where-Object { $_.subject -eq 'gamma' -and $_.detail -match 'none of which has a cloudRegistry entry' }).Count -eq 1) $raw
  Check '17d a profile inside a nested workspace is still found' (@(Rows $r 'cloud-lanes' 'warn' | Where-Object { $_.subject -eq 'delta' }).Count -eq 1) $raw
  Check '17e the summary counts every repo found, mapped or not' (@($r.rows | Where-Object { $_.check -eq 'cloud-lanes' -and $_.kind -eq 'summary' -and $_.detail -match '^4 repo\(s\) declare devcloud lanes: 1 reachable in the cloud, 2 unmapped, 1 mapped to an unregistered workspace$' }).Count -eq 1) $raw
  Check '17f with -All the reachable repos are listed with their lanes' (@(Rows $r 'cloud-lanes' 'ok' | Where-Object { $_.subject -eq 'alpha' -and $_.detail -match 'cloud wsA: 1 lane\(s\) \[gate\]' }).Count -eq 1) $raw
  # an empty scan is said plainly and must not read as "everything is fine"
  $cfgEmpty = [ordered]@{ taskSlotsPerRepo = 3; taskSlotsMachine = 5; leaseIdleMin = 120; minFreeCommitGB = 0; repoRoots = @((Join-Path $tmp 'nowhere')) } | ConvertTo-Json
  [IO.File]::WriteAllText($cfg, $cfgEmpty)
  $r = DJ -All
  Check '17g no profile found -> an ok summary saying where it looked, no finding row' (@(Rows $r 'cloud-lanes' 'warn').Count -eq 0 -and @($r.rows | Where-Object { $_.check -eq 'cloud-lanes' -and $_.kind -eq 'summary' -and $_.detail -match 'no repo under' }).Count -eq 1) $raw
  [IO.File]::WriteAllText($cfg, $cfgText)

  # ---- 18 -Only / -Quiet (2026-11-25): the two questions asked before starting work ("is this install
  # in sync?" / "would this run LOCAL?") must not pay for the whole report, and a typo in a check name
  # must never read as a green report. ONE fixture (a stale index lock) gives exactly one finding, so
  # every assertion below is about the flags and not about the state.
  Reset-State
  $env:AGENTQ_INSTALL_DIR = $inst
  $gdq = New-FakeSlot 'repo' 'task-1'; $null = New-Lock $gdq 10
  $loud = AQ doctor
  $loudLines = @($loud -split "`n")
  $loudFindings = @($loudLines | Where-Object { $_ -match '^(FAIL|warn)\s' }).Count
  Check '18a the fixture is one FAIL and exit 1' ($code -eq 1 -and $loud -match '(?m)^FAIL\s+stale-index-lock' -and $loudFindings -eq 1) "exit=$code findings=$loudFindings"
  Check '18b the full report also prints ok/info rows and the header' (@($loudLines | Where-Object { $_ -match '^(ok|info)\s' }).Count -gt 3 -and $loud -match '(?m)^agentq doctor  ') "ok/info=$(@($loudLines | Where-Object { $_ -match '^(ok|info)\s' }).Count)"
  $quiet = AQ doctor -Quiet
  $quietLines = @($quiet -split "`n")
  Check '18c -Quiet keeps the finding, its hint, the count line and the exit code' ($code -eq 1 -and $quiet -match '(?m)^FAIL\s+stale-index-lock' -and $quiet -match 'hint:' -and @($quietLines)[-1] -match '^doctor: 1 problem\(s\), ') "exit=$code last=$(@($quietLines)[-1])"
  Check '18d -Quiet drops every ok/info row and the header' (@($quietLines | Where-Object { $_ -match '^(ok|info)\s' }).Count -eq 0 -and $quiet -notmatch 'agentq doctor  ') $quiet
  Check '18e -Quiet hides no finding and is strictly shorter' (@($quietLines | Where-Object { $_ -match '^(FAIL|warn)\s' }).Count -eq $loudFindings -and $quietLines.Count -lt $loudLines.Count) "quiet=$($quietLines.Count) loud=$($loudLines.Count)"
  # -Only: the same fixture, one check at a time
  $r = DJ -All -Only stale-index-lock
  Check '18f -Only stale-index-lock: its rows only, same verdict as the whole report' ($code -eq 1 -and -not @(Compare-Object @($r.rows | ForEach-Object check | Select-Object -Unique) @('stale-index-lock'))) $raw
  $r = DJ -All -Only marks
  Check '18g -Only marks never looks at the lock: no stale-index-lock row, exit 0' ($code -eq 0 -and @($r.rows | Where-Object { $_.check -eq 'stale-index-lock' }).Count -eq 0 -and @($r.rows | Where-Object { $_.check -eq 'marks' }).Count -ge 1) "exit=$code raw=$raw"
  $r = DJ -All -Only stale-index-lock,install-proof
  Check '18h -Only accepts a list: both checks ran, nothing else' ($code -eq 1 -and -not @(Compare-Object @($r.rows | ForEach-Object check | Select-Object -Unique) @('install-proof', 'stale-index-lock'))) $raw
  $r = DJ -All -Only nosuch
  Check '18i an unknown check is a usage error (exit 2) naming it AND listing the valid ones' ($code -eq 2 -and $raw -match 'unknown check\(s\): nosuch' -and $raw -match 'cloud-lanes, daemons|daemons, cloud-lanes|cloud-lanes') $raw
  # MUTATION: with the refusal removed, the same call must come back GREEN (that is what the flag exists
  # to prevent), so 18i is not vacuous. The whole bin is copied: agentq.ps1 dot-sources its siblings.
  $mutPs = Join-Path $tmp 'mutbin'
  Copy-Item (Split-Path -Parent $Aq) $mutPs -Recurse -Force
  $mutDoc = Join-Path $mutPs 'agentq-doctor.ps1'
  $mutAq = Join-Path $mutPs 'agentq.ps1'
  $txt = Get-Content -LiteralPath $mutDoc -Raw
  # `$$` in a -replace REPLACEMENT is one literal dollar: without it .NET reads `$unknown` as a group
  # reference and the mutant line lands as ` = @()`, a syntax error that would prove nothing.
  $txt2 = $txt -replace '\$unknown = @\(\$DoctorOnly \| Where-Object \{ -not \$checks\.Contains\("\$_"\) \}\)', '$$unknown = @()   # MUTANT: the refusal is gone'
  [IO.File]::WriteAllText($mutDoc, $txt2)
  # the parse runs on the WRITTEN mutant: parsing before the write would validate the original (vacuous)
  $mutErrs = $null
  [System.Management.Automation.Language.Parser]::ParseFile($mutDoc, [ref]$null, [ref]$mutErrs) | Out-Null
  Check '18j MUTATION injection happened, the mutant is still valid PowerShell' ($txt2 -ne $txt -and $txt2.Contains('$unknown = @()   # MUTANT') -and @($mutErrs).Count -eq 0) "len $($txt.Length) -> $($txt2.Length) errs=$(@($mutErrs).Count)"
  $mo = @(& pwsh -NoProfile -File $mutAq doctor -Only nosuch -Json 2>&1 | ForEach-Object { "$_" })
  $mcode = $LASTEXITCODE
  $mline = @($mo | Where-Object { $_ -match '^\{.*"rows"' }) | Select-Object -Last 1
  $mrep = if ($mline) { $mline | ConvertFrom-Json } else { $null }
  Check '18k MUTATION without the refusal an unknown check reads as a green report (exit 0, 0 problems)' ($mcode -eq 0 -and $mrep -and [int]$mrep.problems -eq 0 -and @($mrep.rows).Count -le 2) "exit=$mcode out=$($mo -join ' | ')"

  # restore the global switches and the shared install dir for the cleanup path
  $env:AGENTQ_INSTALL_DIR = $inst
  $env:AGENTQ_DOCTOR_NO_STALE = '1'
} finally {
  if ($gitProc) { try { $gitProc.Kill($true) } catch {} }
  Pop-Location
  foreach ($v in $envSet + 'AGENTQ_DOCTOR_FAULT' + 'AGENTQ_DOCTOR_SERIAL' + 'AGENTQ_DOCTOR_NO_STALE') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
