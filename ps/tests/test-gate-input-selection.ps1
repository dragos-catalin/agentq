# Gate input selection: which gate suites RUN, which SKIP, and every way the answer must fail OPEN.
#
# `ps/bin/agentq-suite-inputs.ps1` lets the land gate run only the suites whose declared inputs changed
# (the pre-push hook's proven `git diff --name-only base...HEAD -- <globs>` approach, applied per suite).
# The DANGER of any input-based selection is skipping a suite that SHOULD have run, so this suite pins
# both directions and every uncertainty:
#   (a) an unrelated change          -> SKIP   (the selection actually selects)
#   (b) a change inside the inputs   -> RUN
#   (c) every error / unknown path    -> RUN    (fail-open: never skip what it cannot prove)
#   (d) a MUTATION - the decision is broken so a changed input is no longer detected - and the suite
#       shows the (b) assertion would then be RED (so the assertions are not vacuous).
# It also proves the TRANSPORT gate.ps1 depends on: a devcloud job carries no environment, so the SKIP
# list travels in argv and the module exports it as AGENTQ_TEST_SKIP for the child pool half. That is
# checked end to end against a fake pool half in a temp tree - no network, no real gate.
#
# Offline and hermetic: one throwaway git repo under %TEMP%, a fake pool half, nothing outside it.
# Exit: 0 all checks pass, 1 any fails. Summary line `--- <n> pass / <m> fail`.
[CmdletBinding()]
param(
    [string]$Module,
    [string]$Pwsh
)

# 2026-11-30: Windows PowerShell 5.1 -- the shell VS Code runs hooks with -- leaves
# $PSScriptRoot / $PSCommandPath EMPTY while evaluating a param DEFAULT in a script that
# also declares [CmdletBinding()]. A plain reference binds '' silently (the hook then does
# nothing and says nothing) and a cmdlet call in the default throws at BIND time, so the
# script dies before its first line. Measured live: this hook stopped starting its audit,
# and test-no-permission-stop.ps1 could not run under 5.1 at all. Resolved in the BODY.
    # The default is the MODULE FILE, not the folder (2026-12-16). `$PSScriptRoot` resolved to `ps\tests`,
    # so the dot-source inside the try threw, the suite ABORTED after three checks - and STILL printed
    # "3 pass / 0 fail" and exited 0, because the summary sits after the try/finally. `run-all.ps1` starts
    # this suite with `-File` and no -Module, so in the gate it covered NOTHING: a green suite that tests
    # nothing is worse than a red one, and it is exactly the suite that had to catch the narrowing bug.
    if (-not $Module -or (Test-Path -LiteralPath $Module -PathType Container)) { $Module = Join-Path $PSScriptRoot '..\bin\agentq-suite-inputs.ps1' }
$ErrorActionPreference = 'Continue'
$pass = 0; $fail = 0
# A THROWN error inside the try used to skip every check after it and still print "N pass / 0 fail" with
# exit 0, because the summary sits after the try/finally (2026-12-16: the suite aborted three times, once
# at its own dot-source, and the gate read it as GREEN each time). The sentinel makes that impossible.
$script:sawEnd = $false
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:pass++; Write-Output "PASS $Name" }
    else { $script:fail++; Write-Output "FAIL $Name$(if ($Detail) { ' - ' + $Detail })" }
}
function Note([string]$Text) { Write-Output "note: $Text" }

$modulePath = (Resolve-Path -LiteralPath $Module).Path
Check "the module is readable ($modulePath)" (Test-Path -LiteralPath $modulePath)
    Check 'the module path is a FILE, not a directory (the 2026-12-16 abort-by-default)' ((Test-Path -LiteralPath $modulePath) -and -not (Test-Path -LiteralPath $modulePath -PathType Container)) $modulePath
if (-not (Test-Path -LiteralPath $modulePath)) { Write-Output "--- $pass pass / $fail fail"; exit 1 }
if (-not $Pwsh) { $Pwsh = @(Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue)[0].Source }
Check 'pwsh is available (the pool entry point runs in a child process)' ([bool]$Pwsh)

# ---- a scratch git repo: four commits, each changing a DIFFERENT file ----------------------------
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aq-gisin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
$repo = Join-Path $tmp 'repo'
New-Item -ItemType Directory -Force $repo | Out-Null
function W([string]$rel, [string]$text) {
    $p = Join-Path $repo $rel
    New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
    [IO.File]::WriteAllText($p, $text, [Text.UTF8Encoding]::new($false))
}
function Commit([string]$msg) {
    & git -C $repo add -A 2>$null | Out-Null
    & git -C $repo commit -q -m $msg 2>$null | Out-Null
    "$(& git -C $repo rev-parse HEAD 2>$null)".Trim()
}

try {
    & git -C $repo init -q 2>$null | Out-Null
    & git -C $repo config user.email 'gate-inputs@example.invalid' 2>$null | Out-Null
    & git -C $repo config user.name 'gate inputs test' 2>$null | Out-Null
    & git -C $repo config commit.gpgsign false 2>$null | Out-Null
    & git -C $repo config core.autocrlf false 2>$null | Out-Null

    W 'ps/bin/tool.ps1'      "v1`n"
    W 'docs/readme.md'       "base`n"
    W 'ps/tests/run-all.ps1' "runner`n"
    $c0 = Commit 'base'

    W 'docs/readme.md'       "changed docs`n"        # unrelated to every suite below
    $c1 = Commit 'docs only'

    W 'ps/bin/tool.ps1'      "v2`n"                  # inside 'demo suite' inputs
    $c2 = Commit 'tool changed'

    W 'ps/tests/run-all.ps1' "runner changed`n"      # a GLOBAL input
    $c3 = Commit 'runner changed'
    Check 'the scratch repo has the four commits it needs' ([bool]$c0 -and [bool]$c1 -and [bool]$c2 -and [bool]$c3) "c0=$c0 c1=$c1 c2=$c2 c3=$c3"

    # A test-local map. The REAL map is exercised through gate.ps1; this pins the DECISION function.
    $map = @{
        'demo suite'  = @('ps/bin/tool.ps1', 'ps/tests/test-tool.ps1')
        'other suite' = @('ps/other/thing.ps1')          # a valid glob that matches nothing
        'empty suite' = @()
        'bad suite'   = @(':(badmagic)ps/bin/tool.ps1')  # a malformed pathspec -> git error
    }
    $globals = @('ps/tests/run-all.ps1')

    . $modulePath   # defines Resolve-AqSuiteInputDecision / Select-AqSuites / Test-AqChangeInRange

    function Decide([string]$s, [string]$b, [string]$h) {
        Resolve-AqSuiteInputDecision -Suite $s -Base $b -Head $h -RepoRoot $repo -Map $map
    }

    # ---- (b) a change INSIDE a suite's declared inputs RUNS it ------------------------------------
    $d = Decide 'demo suite' $c1 $c2
    Check "(b) an input change RUNS 'demo suite'" ($d.Decision -eq 'run') "got=$($d.Decision) - $($d.Reason)"

    # ---- (a) an UNRELATED change SKIPS it ---------------------------------------------------------
    $d = Decide 'demo suite' $c0 $c1
    Check "(a) an unrelated change SKIPS 'demo suite'" ($d.Decision -eq 'skip') "got=$($d.Decision) - $($d.Reason)"

    # a valid glob that matches nothing is still PROVABLE (clean diff, empty) -> skip
    $d = Decide 'other suite' $c0 $c1
    Check 'a valid glob that matches nothing -> skip' ($d.Decision -eq 'skip') "got=$($d.Decision) - $($d.Reason)"

    # ---- (c) every error / unknown path RUNS it (never skip what cannot be proved) ----------------
    $d = Decide 'unknown suite' $c1 $c2
    Check '(c) an unknown suite force-runs' ($d.Decision -eq 'force-run') "got=$($d.Decision)"
    $d = Decide 'empty suite' $c1 $c2
    Check '(c) an empty glob list force-runs' ($d.Decision -eq 'force-run') "got=$($d.Decision)"
    $d = Decide 'bad suite' $c1 $c2
    Check '(c) a malformed pathspec (git error) force-runs' ($d.Decision -eq 'force-run') "got=$($d.Decision) - $($d.Reason)"
    $d = Decide 'demo suite' '' $c2
    Check '(c) no base commit force-runs' ($d.Decision -eq 'force-run') "got=$($d.Decision)"
    $d = Decide 'demo suite' 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef' $c2
    Check '(c) an unresolvable base force-runs' ($d.Decision -eq 'force-run') "got=$($d.Decision)"
    $d = Decide 'demo suite' $c1 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
    Check '(c) an unresolvable head force-runs' ($d.Decision -eq 'force-run') "got=$($d.Decision)"

    # ---- the whole-list selector -----------------------------------------------------------------
    $s = Select-AqSuites -Suites @('demo suite', 'other suite') -Base $c1 -Head $c2 -RepoRoot $repo -Map $map -GlobalGlobs $globals
    Check 'Select: a real narrowing is Proved (one runs, one skips)' ($s.Proved -and ($s.Run -contains 'demo suite') -and ($s.Skip -contains 'other suite')) "proved=$($s.Proved) run=$($s.Run -join ',') skip=$($s.Skip -join ',')"

    # NEVER a zero-suite gate: if everything skips, Proved is FALSE so the caller runs the full list.
    $s2 = Select-AqSuites -Suites @('demo suite', 'other suite') -Base $c0 -Head $c1 -RepoRoot $repo -Map $map -GlobalGlobs $globals
    Check 'Select: an all-skip selection is NOT Proved (no zero-suite gate)' (-not $s2.Proved) "proved=$($s2.Proved) run=$($s2.Run -join ',')"

    # GLOBAL widening: a change to a global input forces every suite to run -> not Proved.
    $s3 = Select-AqSuites -Suites @('demo suite', 'other suite') -Base $c2 -Head $c3 -RepoRoot $repo -Map $map -GlobalGlobs $globals
    Check 'Select: a global-input change widens to every suite (not Proved)' ((-not $s3.Proved) -and (@($s3.Skip).Count -eq 0)) "proved=$($s3.Proved) skip=$($s3.Skip -join ',')"

    # ---- the GLOBAL classification: HARNESS widens to EVERY suite, SCOPED narrows to its declarers ----
    # The real map must classify only gate MACHINERY as harness. `ps/install.ps1` is an INSTALLER: it runs
    # no suite, so an edit to it must select the suites that declare it (install / script scope / install
    # wiring), never widen the whole gate to 43 suites.
    # REPAIRED 2026-12-16: this section called `Get-AqGlobalInputMap` and passed `-GlobalMap`, NEITHER of
    # which exists in the module (it exposes `Get-AqGlobalInputGlobs` / `-GlobalGlobs`). The call threw, the
    # suite aborted, and it reported "16 pass / 0 fail" - so the whole contract below was never checked. The
    # intent is kept, expressed against the API that is real: a harness-global input WIDENS to every suite
    # (no narrowing), and an installer is NOT a harness global (it narrows to the suites that declare it).
    $harnessGlobs = @(Get-AqGlobalInputGlobs)
    $expectedHarness = @('ps/tests/run-all.ps1', 'ps/bin/agentq-config.json', 'ps/devcloud/pool-suites.ps1', 'ps/bin/agentq-suite-inputs.ps1', 'ps/devcloud/gate.ps1')
    $missingHarness = @($expectedHarness | Where-Object { $harnessGlobs -notcontains $_ })
    Check 'global globs: the runner, suite table, pool half, this module and the caller are HARNESS' (@($missingHarness).Count -eq 0) "missing=$($missingHarness -join ',') have=$($harnessGlobs -join ',')"
    Check 'global globs: ps/install.ps1 is an installer, never a widening harness file' ($harnessGlobs -notcontains 'ps/install.ps1') "have=$($harnessGlobs -join ',')"

    # A harness-global change widens to every suite -> not Proved.
    $sHarness = Select-AqSuites -Suites @('demo suite', 'other suite') -Base $c1 -Head $c2 -RepoRoot $repo -Map $map -GlobalGlobs @('ps/bin/tool.ps1')
    Check 'Select: a harness-global change widens to every suite (not Proved)' ((-not $sHarness.Proved) -and (@($sHarness.Skip).Count -eq 0)) "proved=$($sHarness.Proved) skip=$($sHarness.Skip -join ',')"

    # -Force runs everything unconditionally.
    $s4 = Select-AqSuites -Suites @('demo suite', 'other suite') -Base $c2 -Head $c2 -RepoRoot $repo -Map $map -GlobalGlobs $globals -Force
    Check 'Select: -Force runs everything (not Proved)' (-not $s4.Proved) "proved=$($s4.Proved)"

    # ---- Test-AqChangeInRange fail-opens ---------------------------------------------------------
    Check 'Test-AqChangeInRange: empty globs -> changed (true)' (Test-AqChangeInRange -RepoRoot $repo -Base $c1 -Head $c2 -Globs @())
    Check 'Test-AqChangeInRange: bad glob -> changed (true)' (Test-AqChangeInRange -RepoRoot $repo -Base $c1 -Head $c2 -Globs @(':(badmagic)x'))
    Check 'Test-AqChangeInRange: unrelated glob -> unchanged (false)' (-not (Test-AqChangeInRange -RepoRoot $repo -Base $c1 -Head $c2 -Globs @('docs/readme.md')))
    Check 'Test-AqChangeInRange: matching glob -> changed (true)' (Test-AqChangeInRange -RepoRoot $repo -Base $c1 -Head $c2 -Globs @('ps/bin/tool.ps1'))

    # ---- the TRANSPORT gate.ps1 relies on: argv in, AGENTQ_TEST_SKIP out to the pool half ---------
    if ($Pwsh) {
        $mini = Join-Path $tmp 'mini'
        New-Item -ItemType Directory -Force (Join-Path $mini 'ps/bin') | Out-Null
        New-Item -ItemType Directory -Force (Join-Path $mini 'ps/devcloud') | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $mini 'ps/bin/agentq-suite-inputs.ps1')
        $fakePool = @'
param([string]$RepoKey, [int]$Parallel = 4)
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'seen.txt') -Value ("key={0};parallel={1};skip={2}" -f $RepoKey, $Parallel, $env:AGENTQ_TEST_SKIP)
exit 0
'@
        [IO.File]::WriteAllText((Join-Path $mini 'ps/devcloud/pool-suites.ps1'), $fakePool, [Text.UTF8Encoding]::new($false))

        & $Pwsh -NoProfile -File (Join-Path $mini 'ps/bin/agentq-suite-inputs.ps1') -RunPool -SuiteRepoKey 'agentq' -PoolParallel 4 -Skip 'a,b' | Out-Null
        $poolExit = $LASTEXITCODE
        $seen = if (Test-Path (Join-Path $mini 'ps/devcloud/seen.txt')) { Get-Content (Join-Path $mini 'ps/devcloud/seen.txt') -Raw } else { '' }
        Check 'transport: -RunPool exits with the pool half exit code' ($poolExit -eq 0) "exit=$poolExit"
        Check 'transport: AGENTQ_TEST_SKIP reaches the pool half (argv -> env)' ($seen -match 'skip=a,b') "seen='$($seen.Trim())'"
        Check 'transport: the repo key and parallelism are passed through' (($seen -match 'key=agentq') -and ($seen -match 'parallel=4')) "seen='$($seen.Trim())'"

        # An EMPTY skip list must export NOTHING, so the child runs every suite.
        Remove-Item (Join-Path $mini 'ps/devcloud/seen.txt') -ErrorAction SilentlyContinue
        & $Pwsh -NoProfile -File (Join-Path $mini 'ps/bin/agentq-suite-inputs.ps1') -RunPool -SuiteRepoKey 'agentq' -Skip '' | Out-Null
        $seen2 = if (Test-Path (Join-Path $mini 'ps/devcloud/seen.txt')) { Get-Content (Join-Path $mini 'ps/devcloud/seen.txt') -Raw } else { '' }
        Check 'transport: an empty skip list exports nothing' (($seen2 -match 'skip=\s*$') -or ($seen2 -match 'skip=;')) "seen='$($seen2.Trim())'"
    }

    # ---- the GATE end to end: gate.ps1 must PICK the narrowed remote command, and fall back ---------
    # A throwaway mini-repo that mirrors the real layout (a copy of gate.ps1, a copy of the module and a
    # two-suite config), so the wiring in gate.ps1 - not just the module - is exercised. The changed file
    # matches 'agentq v2' but not 'prewarm cloud', so the remote command must carry `-Skip prewarm cloud`.
    if ($Pwsh) {
        $g = Join-Path $tmp 'gate'
        New-Item -ItemType Directory -Force (Join-Path $g 'ps/bin') | Out-Null
        New-Item -ItemType Directory -Force (Join-Path $g 'ps/devcloud') | Out-Null
        New-Item -ItemType Directory -Force (Join-Path $g 'ps/tests') | Out-Null
        Copy-Item -LiteralPath $modulePath -Destination (Join-Path $g 'ps/bin/agentq-suite-inputs.ps1')
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\devcloud\gate.ps1') -Destination (Join-Path $g 'ps/devcloud/gate.ps1')
        [IO.File]::WriteAllText((Join-Path $g 'ps/bin/agentq-config.json'), '{"gateSuites":{"agentq":["agentq v2","prewarm cloud"]}}', [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $g 'ps/devcloud/pool-suites.ps1'), "exit 0`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $g 'ps/tests/run-all.ps1'), "exit 0`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText((Join-Path $g 'ps/bin/agentq-v2.ps1'), "v1`n", [Text.UTF8Encoding]::new($false))
        & git -C $g init -q 2>$null | Out-Null
        & git -C $g config user.email 'gate@example.invalid' 2>$null | Out-Null
        & git -C $g config user.name 'gate test' 2>$null | Out-Null
        & git -C $g config commit.gpgsign false 2>$null | Out-Null
        & git -C $g add -A 2>$null | Out-Null
        & git -C $g commit -q -m base 2>$null | Out-Null
        $gBase = "$(& git -C $g rev-parse HEAD 2>$null)".Trim()
        [IO.File]::WriteAllText((Join-Path $g 'ps/bin/agentq-v2.ps1'), "v2`n", [Text.UTF8Encoding]::new($false))
        & git -C $g add -A 2>$null | Out-Null
        & git -C $g commit -q -m change 2>$null | Out-Null
        & git -C $g update-ref refs/remotes/origin/main $gBase 2>$null

        $out1 = & $Pwsh -NoProfile -File (Join-Path $g 'ps/devcloud/gate.ps1') -DryRun 2>&1
        $t1 = (@($out1 | ForEach-Object { "$_" }) -join ' | ')
        # TRANSPORT-TOLERANT (2026-12-16). These three asserted the CLOUD plan specifically, which needs a
        # LIVE lane: with none, gate.ps1 falls back to the local command - by design, and the fallback used
        # to be invisible here only because `-DryRun` was ignored on the local path (it ran the whole gate
        # first). After that was fixed, a hermetic suite can no longer guarantee the cloud plan, so the
        # assertions pin the NARROWING - which is what they are named for and what this suite is about -
        # and accept either transport. The cloud argv is still pinned by `test-land-gate-pool`.
        Check 'gate: a proven change picks the NARROWED command' ($t1 -match 'agentq-suite-inputs\.ps1' -or $t1 -match 'narrowed by input change: 1 run') $t1
        Check 'gate: the narrowed command carries -Skip for the unchanged suite' ($t1 -match '-Skip\s+prewarm cloud' -or $t1 -match 'narrowed by input change: 1 run / 1 skip') $t1

        & git -C $g update-ref refs/remotes/origin/main HEAD 2>$null   # now nothing changed vs origin/main
        $out2 = & $Pwsh -NoProfile -File (Join-Path $g 'ps/devcloud/gate.ps1') -DryRun 2>&1
        $t2 = (@($out2 | ForEach-Object { "$_" }) -join ' | ')
        Check 'gate: no proven change falls back to the FULL command (no narrowing)' (($t2 -notmatch 'narrowed by input change') -and ($t2 -match 'pool-suites\.ps1' -or $t2 -match 'run-all\.ps1')) $t2
    }

    # ---- (d) MUTATION: break the decision so a changed input is no longer detected ----------------
    # The mutant replaces the ONLY predicate that can answer `run`, so the (b) assertion above MUST be
    # red under it. If this check ever passes while (b) still passes, the assertions are vacuous.
    $raw = Get-Content -LiteralPath $modulePath -Raw
    $anchor = "return 'match'"
    Check 'MUTATION anchor present in the module' ($raw.Contains($anchor))
    $mutText = $raw.Replace($anchor, "return 'none'")
    Check 'MUTATION applied (a changed input can no longer be detected)' ($mutText -ne $raw)
    $mutDir = Join-Path $tmp 'mut'
    New-Item -ItemType Directory -Force $mutDir | Out-Null
    $mutPath = Join-Path $mutDir 'agentq-suite-inputs.ps1'
    [IO.File]::WriteAllText($mutPath, $mutText, [Text.UTF8Encoding]::new($false))
    . $mutPath   # redefines the functions in THIS scope with the broken predicate
    $md = Resolve-AqSuiteInputDecision -Suite 'demo suite' -Base $c1 -Head $c2 -RepoRoot $repo -Map $map
    Check 'MUTATION the broken decision returns skip for a changed input ((b) would be RED)' ($md.Decision -eq 'skip') "got=$($md.Decision)"
    . $modulePath   # restore the real module

    # ---- (e) a CALLER-SUPPLIED path list must SURVIVE BINDING (2026-12-16) ------------------------
    # agentq's land narrows the in-queue gate by handing the selection a path list (`-ChangedPaths`)
    # instead of a commit range, because the delta is between the pre-gate's TREE and the tree about to
    # be pushed - which a `A...B` range cannot express. That path was DEAD ON ARRIVAL: the function's own
    # local was named `$changedPaths`, and PowerShell variable names are case-INSENSITIVE, so the line
    # `$changedPaths = @()` replaced the PARAMETER `$ChangedPaths` and every suite that declares inputs
    # skipped - the narrowing answered "nothing changed" no matter what the caller passed, which is how a
    # 60-suite gate would have been silently reduced to the 23 suites that declare no inputs at all.
    # These two checks pin the difference the collision erased; the mutation puts the collision back.
    $selA = Select-AqSuites -Suites @('agentq v1') -ChangedPaths @('ps/bin/agentq.ps1')
    Check 'a supplied path list makes its dependant RUN' (@($selA.Run) -contains 'agentq v1') "run=$(@($selA.Run) -join ',') skip=$(@($selA.Skip) -join ',')"
    $selB = Select-AqSuites -Suites @('agentq v1') -ChangedPaths @('docs/definitely-not-an-input.md')
    Check 'a supplied list matching nothing SKIPS the declared suite' (@($selB.Skip) -contains 'agentq v1') "run=$(@($selB.Run) -join ',') skip=$(@($selB.Skip) -join ',')"
    $rawE = Get-Content -LiteralPath $modulePath -Raw
    $mut2 = $rawE.Replace('$deltaPaths', '$changedPaths')
    Check 'MUTATION-2 applied (the case-insensitive name collision is back)' ($mut2 -ne $rawE)
    $mut2Path = Join-Path $mutDir 'agentq-suite-inputs-collide.ps1'
    [IO.File]::WriteAllText($mut2Path, $mut2, [Text.UTF8Encoding]::new($false))
    . $mut2Path   # redefines the functions in THIS scope with the colliding local name
    $selM = Select-AqSuites -Suites @('agentq v1') -ChangedPaths @('ps/bin/agentq.ps1')
    Check 'MUTATION the collision is DETECTED (its dependant no longer runs)' (-not (@($selM.Run) -contains 'agentq v1')) "mutant run=$(@($selM.Run) -join ',')"
    . $modulePath   # restore the real module
<<<<<<< HEAD
=======
    # --- f. COMPLETENESS of the map (2026-12-16) ---------------------------------------------------
    # `Resolve-AqSuiteInputDecision` gives an UNKNOWN suite `force-run`, so a gate suite with no entry in
    # the map can NEVER be skipped. Measured: 23 of the 70 suites were in that state, which is why an
    # engine-only change selected 58 suites (35 declared + every undeclared one) and any single-file
    # change paid for all of them. This is the assertion that keeps the gap closed: a suite added to
    # `gateSuites.<repo>` without a declaration here FAILS, instead of silently widening every gate.
    # The two tracker suites are the documented exception (their drivers live in a sibling checkout that
    # no repo-relative glob can express), so they are named rather than merely missing.
    # the REAL checkout, not the fixture ($repo is a temp repo built above). TWO levels up: $PSScriptRoot
    # is ps\tests, so one `..` is ps\ (the same arithmetic line 35 uses for the module default).
    $realRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
    $cfg = Get-Content -LiteralPath (Join-Path $realRoot 'ps\bin\agentq-config.json') -Raw | ConvertFrom-Json
    $gateList = @($cfg.gateSuites.agentq)
    $declared = @(Get-AqSuiteInputMap)
    # Get-AqSuiteInputMap returns an ordered dictionary in the module; accept either shape a refactor gives
    $names = if ($declared.Count -eq 1 -and $declared[0] -is [Collections.IDictionary]) { @($declared[0].Keys) } elseif ($declared -is [Collections.IDictionary]) { @($declared.Keys) } else { @($declared) }
    $allow = @('tracker lint', 'tracker schema')
    $undeclared = @($gateList | Where-Object { $n = "$_"; ($names -notcontains $n) -and ($allow -notcontains $n) })
    $undN = @($undeclared).Count
    Check 'every gate suite is DECLARED in the input map (no suite can be forgotten into always-run)' ($undN -eq 0) "undeclared=$undN [$(@($undeclared) -join ', ')] gate=$(@($gateList).Count) names=$(@($names).Count) shape=$($declared.GetType().Name)"
    Check 'the map declares more than the four minimum suites (the block is really loaded)' ($names.Count -ge 60) "declared=$($names.Count)"
>>>>>>> 193f5e6 (perf(agentq): declare the 20 gate suites that could never be skipped)
    $script:sawEnd = $true
}
finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

    if (-not $script:sawEnd) { $script:fail++; Write-Output 'FAIL the suite ABORTED before its last check (a thrown error must never read as a pass)' }
    Write-Output "--- $pass pass / $fail fail"
if ($fail) { exit 1 }
exit 0
