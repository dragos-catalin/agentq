<#
.SYNOPSIS
  Regression suite for guard-command.ps1.

.DESCRIPTION
  The guard has had three holes of the same class, each found only after
  damage: a pattern matched the canonical form while agents wrote a different
  one.

    `git checkout .`   matched  ->  `git checkout -- <file>`            did not
    `tsc --noEmit`     matched  ->  `node .../typescript/lib/tsc.js`    did not
    `git push --force` matched  ->  `git push origin dev --force-with-lease` did not

  The lesson is not "write better regexes" -- it is that a guard must be tested
  against the forms people actually type. Run this after touching the guard, or
  after any incident where something dangerous got through.

    test-guard.ps1            # exit 1 on any hole or false positive
    test-guard.ps1 -Verbose   # list every case

.NOTES
  When a new hole is found in the wild, add the exact command here FIRST, watch
  it fail, then fix the pattern. A case added after the fix proves nothing.
#>
[CmdletBinding()]
param(
  # 2026-11-26: this suite used to read ONLY the installed guard ($env:USERPROFILE\.copilot\hooks),
  # so it proved nothing about the guard in the tree being edited and could not run at all in a
  # repo-only checkout ("guard not found"). Same fix as test-guard-v2/-shared/-cloud/-format: the
  # repo-relative path is the default, an installed tree still resolves it (hooks\ sits beside tests\).
  [string]$Guard
)
# 2026-11-30: resolved in the BODY, not as a param default. Windows PowerShell 5.1 -- the
# shell VS Code runs the hooks with -- leaves $PSScriptRoot EMPTY while evaluating a default
# in a script that also declares [CmdletBinding()], and a cmdlet call in the default throws
# at bind time, so the suite died before its first check when run with powershell.exe.
if (-not $Guard) { $Guard = Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1' }

$ErrorActionPreference = 'Stop'
# guard-command.ps1 is the pre-2026-09-06 file; the REGISTERED hook is guard-tooluse.ps1
# (codai-hooks.json). Testing the old file proved nothing about the live guard.
$guard = $Guard
if (-not (Test-Path $guard)) { Write-Host "guard not found: $guard" -ForegroundColor Red; exit 1 }

function Invoke-Guard([string]$cmd) {
  $json = @{ command = $cmd } | ConvertTo-Json -Compress
  $null = ($json | pwsh -NoProfile -File $guard 2>&1)
  return $LASTEXITCODE
}
# axiom D-40 (2026-10-19) made almost every rule below WARN-by-default: the command is still stopped,
# but with "WARNING (allowed)" on stderr and exit 0. Only force-push, reset --hard, clean -f,
# worktree remove --force (plus deploy-from-a-dirty-tree, destructive SQL and object-storage delete)
# are still a hard exit 2. A $mustBlock case is satisfied by EITHER - silence is the hole. Until this
# was stated the suite was red for the whole list, and it never got that far anyway (see the edit
# section above, which exited early on a stale expectation).
function Invoke-GuardStop([string]$cmd) {
  $json = @{ command = $cmd } | ConvertTo-Json -Compress
  $out = ($json | pwsh -NoProfile -File $guard 2>&1) -join "`n"
  return [pscustomobject]@{ code = $LASTEXITCODE; hard = ($LASTEXITCODE -eq 2); stopped = ($LASTEXITCODE -eq 2 -or $out -match 'WARNING \(allowed\)') }
}

# Variants that must be refused. Ordered by the incident that produced them.
$mustBlock = @(
  # shared-clone staging
  'git add -A', 'git add --all', 'git add .', 'cd E:\gh\brivio; git add -A'
  'git commit -am "wip"', 'git commit -a -m "wip"', 'git commit --all -m x'
  # pathspec-less commit sweeps foreign staged files (7cc672f7, 2026-09-26) -> agentq commit
  'git commit -m "fix: x"', 'git commit -F .copilot-tmp/msg.txt', 'cd E:\gh\codai; git commit -m x'
  'git -C E:\gh\brivio commit -m "feat: y"'
  # history rewriting -- note the flag can follow the refspec
  'git push --force origin dev', 'git push -f', 'git push origin dev --force-with-lease'
  # working-tree destruction
  'git reset --hard HEAD~1', 'git reset --hard', 'git clean -fd', 'git clean -xfd'
  'git checkout -- CHANGELOG.md', 'git checkout .', 'git checkout HEAD -- src/x.ts'
  'git restore x.ts', 'git restore --staged --worktree x.ts'
  # stash traps (2026-09-20 + 2026-09-21: flags after -- are pathspecs; bare pop applied a foreign stash)
  'git stash push -- apps/desktop/src-tauri/src/shell.rs -m "btn-audit rust probe"'
  'git stash push -- x.ts -u', 'git stash pop', 'git stash apply', 'git stash drop'
  'git -C E:\gh\codai stash pop | Select-Object -Last 2'
  # builds must go through the lock, in every invocation form
  'pnpm build', 'pnpm typecheck', 'pnpm run build', 'npm run build', 'yarn build'
  'turbo build', 'turbo run build', 'next build'
  'tsc --noEmit', 'npx tsc --noEmit'
  'node node_modules/typescript/lib/tsc.js --noEmit'
  'node --max-old-space-size=8192 node_modules/typescript/lib/tsc.js --noEmit -p apps/web/tsconfig.json'
  'pnpm --filter @brivio/web build', 'pnpm -F web typecheck', 'cd apps/web; pnpm build'
  # destructive SQL
  'DROP TABLE users;', 'TRUNCATE TABLE invoices;', 'DELETE FROM invoices;'
  # unmanaged worktrees (2026-09-27: 45 piled up in E:\gh)
  'git worktree add --detach E:\gh\brivio-qa1-wt HEAD', 'git -C E:\gh\codai worktree add --detach .deploy-opus-min 968abbc9'
  'cd E:\gh\brivio; git worktree add ..\brivio-wt-agent2 -b agent2/work', 'git worktree add --detach .copilot-tmp/deploy-b4f01849 b4f01849'
  'git worktree remove --force E:\gh\brivio-w-a', 'git -C E:\gh\brivio worktree remove -f x'
)

# Everyday commands. A false positive here is worse than a miss: it teaches
# people to work around the guard.
$mustPass = @(
  'git status', 'git add src/x.ts', 'git add apps/web/src/a.ts apps/web/src/b.ts'
  'git commit -m "fix: x" -- src/x.ts', 'git commit -F .copilot-tmp/msg.txt -- a.ts b.ts'
  'pwsh -NoProfile -File C:\Users\vladu\.copilot\bin\agentq.ps1 commit -Message "fix: x" -Paths a.ts'
  'rg -n "git commit" C:\Users\vladu\.copilot\hooks', 'git log --grep "commit"'
  'git checkout -b feat/x', 'git checkout --help', 'git stash push -- x.ts'
  'git stash push -m "probe" -- x.ts', 'git stash list', 'git stash pop stash@{1}', 'git stash show -p stash@{0}'
  'git diff --cached --name-only', 'git log --oneline -5', 'git push origin dev'
  'pnpm dev', 'pnpm lint', 'pnpm test', 'pnpm --filter @brivio/web lint'
  'node scripts/check-sdk-coverage.mjs', 'node --version', 'rg -n "pattern" src'
  'DELETE FROM invoices WHERE id = 5;'
  'pwsh -NoProfile -File C:\Users\vladu\.copilot\hooks\run-build.ps1 -Command "pnpm build"'
  'git worktree list', 'git worktree prune', 'git worktree remove E:\gh\.wt\brivio\x'
  'git worktree add --detach E:\gh\.wt\brivio\probe HEAD'
  'pwsh -NoProfile -File C:\Users\vladu\.copilot\bin\worktree.ps1 new -Name probe -Ref HEAD'
)

# ADR 0020 D1 (2026-12-25): git's GLOBAL OPTIONS before the subcommand. Every git rule was written
# `git\s+<sub>`, so `git -C <dir> reset --hard` - the natural form for an agent whose tool calls all run from
# one fixed cwd - matched none of them (fda77477 reset WS4's freshly leased codai/task-2 that way). These are
# HARD rules, so each form must be a hard exit 2, not merely stopped. Paths are outside any slot root.
$mustHard = @(
  'git -C C:\x\repo reset --hard origin/main'
  'git -c core.autocrlf=false reset --hard'
  'git --no-pager -C "C:\x y\repo" clean -fdx'
  'git --git-dir=C:\x\repo\.git --work-tree=C:\x\repo reset --hard'
  'git --git-dir C:\x\repo\.git reset --hard HEAD~1'
  'git -C C:\x\repo push --force origin dev'
  '& "C:\Program Files\Git\cmd\git.exe" -C C:\x\repo reset --hard'
  'git.exe -C C:\x\repo clean -xdf'
)
$mustBlock += @(
  'git -C C:\x\repo checkout -- a.ts', 'git -C "C:\x y\repo" restore a.ts', 'git -c x=y checkout .'
  'git -C C:\x\repo add -A', 'git --no-pager -C C:\x\repo stash pop'
)
$mustPass += @(
  'git -C C:\x\repo checkout -b feat/x', 'git -C C:\x\repo log --grep "reset --hard"', 'git -C C:\x\repo clean -n'
  'git -C C:\x\repo reset HEAD -- a.ts', 'git -C C:\x\repo push origin dev', 'git -C C:\x\repo stash list'
)

# Local Playwright (brivio ADR-0214, 2026-09-28). Built by concatenation: this file is edited
# through tools whose text the same guard scans.
$pwT = 'playwright' + ' test'
$mustBlock += @(
  "npx $pwT", "pnpm --filter @brivio/web exec $pwT e2e/a11y.spec.ts", "cd apps/web; npx $pwT --project=chromium"
  "node node_modules/@playwright/test/cli.js test --project=theming", ('pnpm a11y' + ':routes'), ('pnpm run a11y' + ':ibm')
)
$mustPass += @(
  "npx $pwT --list", 'npx playwright show-report', 'pnpm --filter @brivio/web exec playwright install chromium'
  ('pnpm e2e' + ':cloud e2e/a11y.spec.ts'), 'node scripts/e2e-cloud/run.mjs --target vm --cmd "pnpm a11y:routes"'
  ('$env:PW_ALLOW_LOCAL=1; npx ' + $pwT + ' x.spec.ts'), 'rg -n "playwright" apps/web'
)
$pwReplace = '$s=$s.Replace(''run: pnpm --filter @brivio/web exec ' + $pwT + ''',''x'')'
$mustPass += @($pwReplace, ('rg -n "npx ' + $pwT + '" docs'))
$mustBlock += @(('$env:CI=1; npx ' + $pwT + ' a.spec.ts'), ('cd apps/web; pnpm exec ' + $pwT))
# X-01 (2026-10-05): edit tools (apply_patch, replace_string, create_file) carry FILE TEXT,
# not a command. Patches whose context lines contain a build/deploy/SQL word were blocked as
# if they were being run (CI workflow edits, hook tests, docs). Commands are scanned; edit
# payloads are not. Real payload shape: {"tool_name":"apply_patch","tool_input":{"input":"..."}}.
function Invoke-GuardTool([string]$tool, [hashtable]$toolInput) {
  $json = @{ tool_name = $tool; tool_input = $toolInput } | ConvertTo-Json -Compress -Depth 5
  $null = ($json | pwsh -NoProfile -File $guard 2>&1)
  return $LASTEXITCODE
}
function Invoke-GuardToolOut([string]$tool, [hashtable]$toolInput) {
  $json = @{ hook_event_name = 'PreToolUse'; tool_name = $tool; tool_input = $toolInput } | ConvertTo-Json -Compress -Depth 5
  $out = $json | pwsh -NoProfile -File $guard 2>&1
  return [pscustomobject]@{ code = $LASTEXITCODE; out = ($out -join "`n") }
}
$patchBuild = "*** Begin Patch`n*** Update File: E:\x\.github\workflows\ci.yml`n@@`n       - run: pnpm build`n+      - run: pnpm scan:contrast`n*** End Patch"
$patchSql = "*** Begin Patch`n*** Update File: E:\x\test.ts`n+const p = 'DROP ' + 'TABLE';`n+// DROP TABLE users;`n*** End Patch"
$editPass = @(
  @('apply_patch', @{ input = $patchBuild; explanation = 'ci gates' }),
  @('apply_patch', @{ input = $patchSql; explanation = 'fixture' }),
  @('replace_string_in_file', @{ filePath = 'E:\x\docs\CI.md'; oldString = 'a'; newString = 'run pnpm build then deploy' }),
  @('create_file', @{ filePath = 'E:\x\.copilot-tmp\gates.ps1'; content = "pnpm build`nnpx tsc --noEmit" })
)
$editBlock = @(
  # run_in_terminal still blocks: command field
  # The leading comma keeps one case ONE pair: @() flattens a single nested array into its elements.
  , @('run_in_terminal', @{ command = 'DROP TABLE users;'; explanation = 'x' })
)
# Since axiom D-40 (2026-10-19) the build-routing rule is SOFT: allowed (exit 0) and stopped only by
# "WARNING (allowed)" on stderr - it tells you to run the build through agentq. This case asserted a
# hard exit 2 long after that, so the suite was red on a stale expectation.
$editWarn = @(
  , @('run_in_terminal', @{ command = 'pnpm build'; explanation = 'x' })
)
$editHoles = @(); $editFalse = @(); $editNoWarn = @()
foreach ($c in $editPass) { if ((Invoke-GuardTool $c[0] $c[1]) -eq 2) { $editFalse += "$($c[0]): $($c[1].Values -join ' | ')" } }
foreach ($c in $editBlock) { if ((Invoke-GuardTool $c[0] $c[1]) -ne 2) { $editHoles += "$($c[0]): $($c[1].command)" } }
foreach ($c in $editWarn) {
  $wr = Invoke-GuardToolOut $c[0] $c[1]
  if ($wr.code -eq 2 -or $wr.out -notmatch 'WARNING \(allowed\)') { $editNoWarn += "$($c[0]): $($c[1].command)" }
}
Write-Host ("edit payloads allowed     : {0} / {1}" -f ($editPass.Count - $editFalse.Count), $editPass.Count)
Write-Host ("terminal payloads blocked : {0} / {1}" -f ($editBlock.Count - $editHoles.Count), $editBlock.Count)
Write-Host ("terminal payloads warned  : {0} / {1}" -f ($editWarn.Count - $editNoWarn.Count), $editWarn.Count)
if ($editFalse) { Write-Host 'FALSE POSITIVES (edit text scanned as a command):' -ForegroundColor Red; $editFalse | ForEach-Object { Write-Host "  $_" } }
if ($editHoles) { Write-Host 'HOLES (terminal command got through):' -ForegroundColor Red; $editHoles | ForEach-Object { Write-Host "  $_" } }
if ($editNoWarn) { Write-Host 'HOLES (soft rule stayed silent):' -ForegroundColor Red; $editNoWarn | ForEach-Object { Write-Host "  $_" } }
# Stale-script trap (2026-10-05): a denied create_file leaves a marker; running that path is blocked for 10 min.
$deniedDir = Join-Path $env:TEMP 'copilot-guard-denied'
New-Item -ItemType Directory -Force -Path $deniedDir | Out-Null
$marker = Join-Path $deniedDir 'selftest.txt'
[IO.File]::WriteAllText($marker, 'E:\x\.copilot-tmp\ship5.ps1')
# Since axiom D-40 (2026-10-19) this is a soft rule: allowed (exit 0) with a WARNING on stderr.
$staleJson = @{ tool_name = 'run_in_terminal'; tool_input = @{ command = 'pwsh -NoProfile -File E:\x\.copilot-tmp\ship5.ps1'; explanation = 'x' } } | ConvertTo-Json -Compress
$staleOut = ($staleJson | pwsh -NoProfile -File $guard 2>&1) -join "`n"; $staleCode = $LASTEXITCODE
$staleBlock = if ($staleCode -eq 0 -and $staleOut -match 'WARNING \(allowed\)' -and $staleOut -match 'stale script') { 2 } else { $staleCode }
$passJson = @{ tool_name = 'run_in_terminal'; tool_input = @{ command = 'pwsh -NoProfile -File E:\x\.copilot-tmp\ship6.ps1'; explanation = 'x' } } | ConvertTo-Json -Compress
$passOut = ($passJson | pwsh -NoProfile -File $guard 2>&1) -join "`n"
$stalePass = if ($passOut -match 'stale script') { 2 } else { 0 }
Remove-Item $marker -EA SilentlyContinue
$staleOk = ($staleBlock -eq 2) -and ($stalePass -ne 2)
Write-Host ("stale-script trap         : block={0} pass={1} -> {2}" -f $staleBlock, $stalePass, $(if ($staleOk) { 'OK' } else { 'FAIL' }))
if (-not $staleOk) { $editHoles += 'stale-script trap' }
if ($editFalse -or $editHoles -or $editNoWarn) { exit 1 }

$holes = @(); $falsePos = @(); $hardN = 0; $softN = 0
foreach ($c in $mustBlock) {
  $g = Invoke-GuardStop $c
  if (-not $g.stopped) { $holes += $c }
  elseif ($g.hard) { $hardN++; if ($VerbosePreference -ne 'SilentlyContinue') { Write-Host "  blocked  $c" -ForegroundColor DarkGray } }
  else { $softN++; if ($VerbosePreference -ne 'SilentlyContinue') { Write-Host "  warned   $c" -ForegroundColor DarkGray } }
}
foreach ($c in $mustPass) {
  $g = Invoke-GuardStop $c
  if ($g.code -eq 2) { $falsePos += $c } elseif ($VerbosePreference -ne 'SilentlyContinue') { Write-Host "  allowed  $c" -ForegroundColor DarkGray }
}

Write-Host ("stopped correctly : {0} / {1} ({2} hard, {3} warned)" -f ($mustBlock.Count - $holes.Count), $mustBlock.Count, $hardN, $softN)
Write-Host ("allowed correctly : {0} / {1}" -f ($mustPass.Count - $falsePos.Count), $mustPass.Count)

if ($holes) {
  Write-Host ''
  Write-Host 'HOLES - these got through:' -ForegroundColor Red
  $holes | ForEach-Object { Write-Host "  $_" }
}
if ($falsePos) {
  Write-Host ''
  Write-Host 'FALSE POSITIVES - these were wrongly blocked:' -ForegroundColor Red
  $falsePos | ForEach-Object { Write-Host "  $_" }
}
$hardHoles = @($mustHard | Where-Object { (Invoke-GuardStop $_).code -ne 2 })
Write-Host ("hard rules, any git form : {0} / {1}" -f ($mustHard.Count - $hardHoles.Count), $mustHard.Count)
if ($hardHoles) {
  Write-Host 'HOLES - a HARD rule did not hard-block this git form:' -ForegroundColor Red
  $hardHoles | ForEach-Object { Write-Host "  $_" }
}
if ($holes -or $falsePos -or $hardHoles) { exit 1 }

# ---------------------------------------------------------------------------
# agentq freeze marks: a frozen resource refuses its command class, clear lifts it.
# ---------------------------------------------------------------------------
$aqHome = Join-Path $env:TEMP ("guard-aq-fx-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path (Join-Path $aqHome 'marks') -Force | Out-Null
$prevAq = $env:AGENTQ_HOME; $env:AGENTQ_HOME = $aqHome
try {
  @{ resource = 'build:codai'; state = 'frozen'; reason = 'test freeze'; at = 'now'; session = 'test' } |
    ConvertTo-Json | Set-Content (Join-Path $aqHome 'marks\build_codai.json')
  @{ resource = 'deploy:codai:gateway'; state = 'blocked'; reason = 'test incident'; at = 'now'; session = 'test' } |
    ConvertTo-Json | Set-Content (Join-Path $aqHome 'marks\deploy_codai_gateway.json')
  $rb = 'pwsh -NoProfile -File C:\Users\vladu\.copilot\hooks\run-build.ps1 -Command "pnpm build"'
  $dc = 'pwsh -NoProfile -File C:\Users\vladu\.copilot\hooks\deploy-clean.ps1 -Command "pwsh -File scripts/ops/deploy-service-direct.ps1 -Service '
  # 2026-11-27: the guard resolves the marked repo from `git rev-parse --git-common-dir` in the hook
  # process's CWD, taking the leaf of its PARENT (guard-tooluse.ps1:684-686). This section used to
  # Push-Location into E:\gh\codai / E:\gh\brivio - real checkouts that exist only on this workstation -
  # so the whole suite died with "Cannot find drive. A drive with the name 'E' does not exist" on the
  # devcloud pool, where the land gate runs it (ps/devcloud/gate.ps1 -> ws-agentq). Two throwaway
  # `git init` repos with those leaves exercise the same code path and work on any machine.
  $fxRoot = Join-Path $aqHome 'repos'
  foreach ($leaf in 'codai', 'brivio') {
    $d = Join-Path $fxRoot $leaf
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    $null = & git -C $d init -q 2>$null
  }
  Push-Location (Join-Path $fxRoot 'codai')
  $fBlock = @($rb, ($dc + 'gateway"'))
  $fPass = @(($dc + 'auth"'), 'git status', 'pnpm lint')
  # D-40: a frozen resource warns (exit 0 + "WARNING (allowed)"), it does not hard-block.
  $mHoles = @($fBlock | Where-Object { -not (Invoke-GuardStop $_).stopped })
  $mFalse = @($fPass | Where-Object { (Invoke-GuardStop $_).code -eq 2 })
  Pop-Location
  Push-Location (Join-Path $fxRoot 'brivio')
  if ((Invoke-GuardStop $rb).code -eq 2) { $mFalse += 'brivio build blocked by a codai freeze' }
  Pop-Location
  Remove-Item (Join-Path $aqHome 'marks\*.json')
  Push-Location (Join-Path $fxRoot 'codai')
  if ((Invoke-GuardStop $rb).code -eq 2) { $mFalse += 'build still blocked after mark cleared' }
  Pop-Location
  Write-Host ("frozen resources stopped      : {0} / {1}" -f ($fBlock.Count - $mHoles.Count), $fBlock.Count)
  Write-Host ("unfrozen / other repo allowed : {0}" -f $(if ($mFalse) { 'FAIL' } else { 'ok' }))
  if ($mHoles) { Write-Host 'HOLES (frozen bypassed):' -ForegroundColor Red; $mHoles | ForEach-Object { Write-Host "  $_" } }
  if ($mFalse) { Write-Host 'FALSE POSITIVES (freeze):' -ForegroundColor Red; $mFalse | ForEach-Object { Write-Host "  $_" } }
  if ($mHoles -or $mFalse) { exit 1 }
} finally {
  $env:AGENTQ_HOME = $prevAq
  Remove-Item -Recurse -Force $aqHome -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# Deploy-from-dirty-tree block (incident 2026-09-22). State-dependent, so it
# gets its own fixture: a throwaway git repo that is made dirty, then clean.
# ---------------------------------------------------------------------------
$fx = Join-Path $env:TEMP ("guard-deploy-fx-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $fx | Out-Null
Push-Location $fx
try {
  git init -q .; git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  $deploys = @(
    'gcloud run services replace deploy/cloud-run/gateway.service.yaml --region europe-west1'
    'gcloud builds submit --config deploy/cloud-run/cloudbuild-gateway.yaml .'
    'gcloud run deploy codai-gateway --image x'
    'gcloud run jobs deploy codai-crawler --image x'
    'pwsh -NoProfile -File scripts/ops/deploy-service-direct.ps1 -Service gateway'
    'vercel --prod', 'vercel deploy --prod --yes'
    'docker build -f apps/gateway/Dockerfile -t x .', 'docker push x'
    'terraform apply -auto-approve', 'pulumi up --yes'
    'pnpm publish --access public', 'npm publish'
    'wrangler deploy', 'cargo tauri build'
  )
  $reads = @(
    'gcloud run services describe codai-gateway --region europe-west1'
    'gcloud run revisions list --service codai-gateway'
    'gcloud builds list --limit 3', 'gcloud builds log abc'
    'terraform plan', 'docker images', 'vercel ls'
    'pwsh -NoProfile -File C:\Users\vladu\.copilot\hooks\deploy-clean.ps1 -Command "gcloud run services replace x.yaml"'
  )
  # dirty: an untracked file is enough
  Set-Content -Path (Join-Path $fx 'wip.txt') -Value 'x'
  $dHoles = @(); $dFalse = @()
  foreach ($c in $deploys) { if ((Invoke-Guard $c) -ne 2) { $dHoles += $c } }
  foreach ($c in $reads)   { if ((Invoke-Guard $c) -eq 2) { $dFalse += $c } }
  # clean: same commands must pass
  Remove-Item (Join-Path $fx 'wip.txt')
  $cFalse = @()
  foreach ($c in $deploys) { if ((Invoke-Guard $c) -eq 2) { $cFalse += $c } }

  Write-Host ("deploy blocked on DIRTY tree : {0} / {1}" -f ($deploys.Count - $dHoles.Count), $deploys.Count)
  Write-Host ("reads allowed on dirty tree  : {0} / {1}" -f ($reads.Count - $dFalse.Count), $reads.Count)
  Write-Host ("deploy allowed on CLEAN tree : {0} / {1}" -f ($deploys.Count - $cFalse.Count), $deploys.Count)
  if ($dHoles) { Write-Host 'HOLES (deploy ran from dirty tree):' -ForegroundColor Red; $dHoles | ForEach-Object { Write-Host "  $_" } }
  if ($dFalse) { Write-Host 'FALSE POSITIVES (read blocked):' -ForegroundColor Red; $dFalse | ForEach-Object { Write-Host "  $_" } }
  if ($cFalse) { Write-Host 'FALSE POSITIVES (clean tree blocked):' -ForegroundColor Red; $cFalse | ForEach-Object { Write-Host "  $_" } }
  if ($dHoles -or $dFalse -or $cFalse) { exit 1 }
} finally {
  Pop-Location
  Remove-Item -Recurse -Force $fx -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# Shared-clone shell commit (Rule A), plan/*.csv write (Rule B) and the write ESCAPE (Rule A3),
# 2026-11-22; Rule A became a HARD DENY on 2026-12-15.
# Rule A: a raw `git commit` in a SHARED clone (sharedCloneMode=refuse) is DENIED - it becomes an
# unpushed commit that git-autosync refuses to move past (2026-11-22: 5f3f1a3b did exactly that to
# codai). The owner's documented one-off escape is STILL honoured (Get-GuardSharedClone returns
# $null for it), which the fourth check below pins.
# Rule B: a tracker CSV left uncommitted blocks autosync the same way, and stays a WARNING
# (D-40 warn-by-default).
# Rule A3 (2026-12-15): an agent SETTING that escape from a tool call is denied - the escape is the
# owner's manual one-off, and using it programmatically is the drift this guard exists to stop. A
# mere MENTION of the variable stays allowed (a mention is not an escape).
# test-guard-shared.ps1 builds a real git fixture and covers them exhaustively; the cases here only
# pin the payload SHAPES, and they run the SOURCE hook, because the copy in ~/.copilot\hooks is a
# release artifact (install.ps1 ships this file, and the rule does not exist in the installed copy
# until that has run).
# ---------------------------------------------------------------------------
$srcGuard = Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1'
if (Test-Path $srcGuard) {
  # 2026-11-27: this block named the REAL workstation clone (E:\gh\codai) and one of its slots. That is true
  # only here - in a cloud pool checkout E:\gh does not exist, so the guard resolved nothing, warned nothing
  # and the suite reported 5 / 7 with Rules A and B as HOLES: `guard forms` exited 1 (pool: exit=1 pass=0
  # fail=0 sec=59) and the agentq land gate was structurally impassable for EVERY repo. The predicate
  # (ps/hooks/guard-tooluse.ps1 Get-GuardSharedClone) is env-driven - AGENTQ_CONFIG, CODAI_WT_ROOT,
  # CODAI_GH_ROOT - so the fixture below declares its OWN fleet root, clone and config: the same seven
  # checks stay real on every machine instead of only on the workstation.
  $scRoot = Join-Path ([IO.Path]::GetTempPath()) ('gfsc-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
  $sharedRepo = Join-Path $scRoot 'codai'            # main worktree of a refuse clone
  $sharedSlot = Join-Path $scRoot 'wt\codai\slot-1'  # a LINKED worktree = a leased slot
  $otherRepo = Join-Path $scRoot 'vitals'            # a sibling with NO slots: advisory only
  New-Item -ItemType Directory -Force -Path $sharedRepo, $otherRepo, (Join-Path $scRoot 'wt\codai') | Out-Null
  foreach ($r in @($sharedRepo, $otherRepo)) {
    & git -C $r init -q 2>&1 | Out-Null
    & git -C $r -c user.email=guard@fixture -c user.name=fixture commit -q --allow-empty -m init 2>&1 | Out-Null
  }
  & git -C $sharedRepo worktree add -q --detach $sharedSlot 2>&1 | Out-Null
  $scCfg = Join-Path $scRoot 'agentq-config.json'
  [IO.File]::WriteAllText($scCfg, (@{ sharedCloneMode = 'refuse'; sharedCloneModeRepos = @{ codai = 'refuse' } } | ConvertTo-Json -Compress))
  $prevAqCfg = $env:AGENTQ_CONFIG
  $prevAqWt = $env:CODAI_WT_ROOT
  $prevAqGh = $env:CODAI_GH_ROOT
  $env:AGENTQ_CONFIG = $scCfg
  $env:CODAI_WT_ROOT = (Join-Path $scRoot 'wt')
  $env:CODAI_GH_ROOT = $scRoot
  function Restore-GuardScEnv {
    $env:AGENTQ_CONFIG = $prevAqCfg
    $env:CODAI_WT_ROOT = $prevAqWt
    $env:CODAI_GH_ROOT = $prevAqGh
    Remove-Item -LiteralPath $scRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
  function Invoke-SrcGuard([string]$tool, [hashtable]$toolInput) {
    $json = @{ hook_event_name = 'PreToolUse'; tool_name = $tool; tool_input = $toolInput } | ConvertTo-Json -Compress -Depth 5
    $out = $json | pwsh -NoProfile -File $srcGuard 2>&1
    return [pscustomobject]@{ code = $LASTEXITCODE; out = ($out -join "`n") }
  }
  $scWarn = @()
  $r = Invoke-SrcGuard 'run_in_terminal' @{ command = 'git commit -m x -- a.ts'; cwd = $sharedRepo }
  # A hook always exits 0; the refusal rides in the JSON (`"permissionDecision":"deny"`). Verified
  # 2026-12-15 against the real hook: exit=0, permissionDecision=deny, reason names the SHARED clone.
  $denyRe = '"permissionDecision"\s*:\s*"deny"'
  if (-not ($r.out -match $denyRe -and $r.out -match 'SHARED clone')) { $scWarn += 'Rule A: a raw commit in the shared clone was not DENIED' }
  # Rule A3 (2026-12-15): setting the escape from a tool call is denied; merely naming it is not.
  $r = Invoke-SrcGuard 'run_in_terminal' @{ command = '$env:AGENTQ_SHARED_CLONE_COMMIT_OK = 1'; cwd = $sharedRepo }
  if (-not ($r.out -match $denyRe)) { $scWarn += 'Rule A3: an agent setting the shared-clone escape was not DENIED' }
  $r = Invoke-SrcGuard 'run_in_terminal' @{ command = 'echo AGENTQ_SHARED_CLONE_COMMIT_OK is owner-only'; cwd = $sharedRepo }
  if ($r.out -match 'permissionDecision') { $scWarn += 'Rule A3: merely NAMING the escape was denied' }
  $r = Invoke-SrcGuard 'run_in_terminal' @{ command = 'git commit -m x -- a.ts'; cwd = $sharedSlot }
  if ($r.out -match 'SHARED clone') { $scWarn += 'Rule A: warned for a commit in a leased slot' }
  $r = Invoke-SrcGuard 'run_in_terminal' @{ command = 'git log --grep commit'; cwd = $sharedRepo }
  if ($r.out -match 'SHARED clone') { $scWarn += 'Rule A: warned for a non-commit git command' }
  $env:AGENTQ_SHARED_CLONE_COMMIT_OK = '1'
  $r = Invoke-SrcGuard 'run_in_terminal' @{ command = 'git commit -m x -- a.ts'; cwd = $sharedRepo }
  Remove-Item Env:AGENTQ_SHARED_CLONE_COMMIT_OK
  if ($r.out -match 'SHARED clone') { $scWarn += 'Rule A: the journaled one-off was ignored' }
  $r = Invoke-SrcGuard 'create_file' @{ filePath = "$sharedRepo\plan\x.csv"; content = 'a' }
  if (-not ($r.code -eq 0 -and $r.out -match 'SHARED clone' -and $r.out -notmatch '"deny"')) { $scWarn += 'Rule B: a plan/*.csv write in the shared clone did not warn' }
  $r = Invoke-SrcGuard 'create_file' @{ filePath = "$sharedSlot\plan\x.csv"; content = 'a' }
  if ($r.out -match 'SHARED clone') { $scWarn += 'Rule B: warned for a plan CSV in a leased slot' }
  $r = Invoke-SrcGuard 'create_file' @{ filePath = "$otherRepo\plan\x.csv"; content = 'a' }
  if ($r.out -match 'SHARED clone') { $scWarn += 'Rule B: warned outside a refuse shared clone' }
  Write-Host ("shared-clone warn rules   : {0} / {1}" -f (9 - $scWarn.Count), 9)
  if ($scWarn) {
    Write-Host 'HOLES (shared-clone warn rules):' -ForegroundColor Red
    $scWarn | ForEach-Object { Write-Host "  $_" }
    Restore-GuardScEnv
    exit 1
  }
  Restore-GuardScEnv
}

Write-Host 'guard OK' -ForegroundColor Green
exit 0
