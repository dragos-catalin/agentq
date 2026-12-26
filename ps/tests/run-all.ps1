# Runs every ps/ test suite against THIS checkout (not the installed copy). Exit 0 only if all pass.
# No arguments = every suite, one after another: ps/install.ps1 depends on that and on the exit code.
#   -Only a,b / -Skip a,b   suite names (exact, case-insensitive; one comma-separated value also works)
#   -RepoSuites             run the persisted gate list for this repo (bin/agentq-config.json ->
#                           gateSuites.<repo>, env AGENTQ_CONFIG overrides the file). With -List it
#                           prints the resolved names. A missing key or an unknown name exits 2.
#   -List                   print the suite names (the resolved ones with -RepoSuites), exit 0
#   -LogDir <dir>           full output of every suite in <dir>\<name>.log
#   -TimeoutMin n           kill a suite (whole process tree) after n minutes and count it as failed
#   -Parallel n            run up to n suites at once (default 1 = one after another). Suites that must
#                          own the machine (install, term interrupt, reap terminals, git-autosync,
#                          guard cloud, deploy guard, agentq v3) still run alone: the pool drains first.
#   env AGENTQ_TEST_SKIP    comma list, merged into -Skip
#   -LastGreen              print the last green FULL run (hash + time + seconds) and exit 0/1
# A full green run records <root>\.copilot-tmp\last-green.json: the hash of every file under ps/ plus
# the PowerShell build. install.ps1 uses it to skip a repeat of the same content (2026-11-20: a full
# run was ~30 min, so an install that changes nothing must not pay it again). Anything under ps/ that
# changes makes the hash differ, so the record can only ever be a LIE if the tests depend on something
# outside ps/ (env, a machine tool) - `install.ps1 -Full` and this -LastGreen are the way to check.
# Exit: 0 all pass, 1 a suite failed or nothing ran, 2 bad arguments. More: README.md next to this file.
[CmdletBinding(PositionalBinding = $false)]
param([string[]]$Only, [string[]]$Skip, [switch]$List, [switch]$RepoSuites, [switch]$LastGreen, [string]$LogDir, [int]$TimeoutMin = 0, [int]$Parallel = 1,
  [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest)
$ErrorActionPreference = 'Continue'
# Without this a second bare word would bind to the next parameter (-Only a b = "skip b").
if ($Rest) { Write-Host "run-all: unexpected argument(s): $($Rest -join ' ') - pass several suite names as ONE comma-separated value, e.g. -Only 'args,slo'"; exit 2 }
if ($TimeoutMin -lt 0) { Write-Host 'run-all: -TimeoutMin must be 0 (no limit) or more'; exit 2 }
if ($Parallel -lt 1 -or $Parallel -gt 16) { Write-Host 'run-all: -Parallel must be 1..16'; exit 2 }
$root = Split-Path -Parent $PSScriptRoot
$bin = Join-Path $root 'bin'; $hooks = Join-Path $root 'hooks'
# test-agentq.ps1 resolves agentq.ps1 next to itself: run it from a temp copy beside bin/.
$stage = Join-Path ([IO.Path]::GetTempPath()) ('aq-runall-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
# The tracker-lint suite lives at the REPOSITORY root (tools\), not under ps\: vitest runs it from there,
# while this runner - which also runs INSTALLED, where the suite sits in bin\ beside agentq.ps1 - needs
# whichever copy exists. Resolved into a variable BEFORE the table on purpose: the table's own guard
# (test-install-wiring.ps1) extracts a map-key requirement from every `Join-Path <var> '<file>'` in it, and
# a bare `node '<path>'` is not a file the install map has to carry under ps\.
$trackerLint = Join-Path $PSScriptRoot 'tracker-lint.test.mjs'
if (-not (Test-Path -LiteralPath $trackerLint)) { $trackerLint = Join-Path (Split-Path -Parent $root) 'tools\tracker-lint.test.mjs' }
# The registry-schema suite is resolved the same way, and for the same reason: it lives at the
# REPOSITORY root (tools\) via vitest, but the installed gate runs it from bin\ beside agentq.ps1.
$trackerSchema = Join-Path $PSScriptRoot 'validate-registry.test.mjs'
if (-not (Test-Path -LiteralPath $trackerSchema)) { $trackerSchema = Join-Path (Split-Path -Parent $root) 'tools\validate-registry.test.mjs' }
$suites = [ordered]@{
  'agentq v1'      = @('-File', (Join-Path $stage 'test-agentq.ps1'))
  # 2026-12-05: the draft-resolution tool (bin/git-archive-drafts.ps1) archives stale unowned drafts and
  # RESTORES tracked-but-missing files. Its proof lived only under .scratch, so a regression in the
  # restore / archive / live-deletion-guard / idempotence path would have shipped green. The suite runs the
  # real tool against 6 property assertions and 4 mutants that must each break one.
  'archive drafts' = @('-File', (Join-Path $PSScriptRoot 'test-git-archive-drafts.ps1'), '-Sut', (Join-Path $bin 'git-archive-drafts.ps1'))
  'agentq v3'      = @('-File', (Join-Path $stage 'test-agentq-v3.ps1'))
  # 2026-12-15: the profiler is the only instrument that measures the FLEET (per-repo land wait, gate
  # cost, workspace sharing) and it was registered nowhere - not installed, not gated - so a regression
  # in its verdict would have shipped green. The suite drives Compare-ProfileBaseline out of
  # bin\agentq-profile.ps1 by AST and pins both directions: a regression is reported, and an unchanged
  # (or improved) shape is NOT. It deliberately asserts that `depth` alone is never a finding, because a
  # depth-based gate would fail on the land it just queued itself.
  'profiler regression' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-profile.ps1'))
  # 2026-12-16: the two land guards that shipped today must run IN THE GATE, not only when someone remembers
  # to start them by hand - an unpinned guard is one refactor away from being decorative. Covers the
  # anti-revert detector (`Test-LandRevert`: a land may not undo lines main gained after the topic forked)
  # and the slow-gate threshold (`Test-GateSlow`, the owner's "a gate over 15 min must be visible from the
  # machinery" ask). Hermetic: a temp fixture repo, no machine state, ~6 s.
  'land revert guard'   = @('-File', (Join-Path $PSScriptRoot 'test-land-revert-guard.ps1'))
  'agentq v2'      = @('-File', (Join-Path $PSScriptRoot 'test-agentq-v2.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-30 (priority classes): the class layer over the already non-FIFO rank (ADR 0002). The class
  # offsets live in bin\agentq-v2.ps1, so the suite drives the LIVE agentq.ps1. Registered here AND in
  # gateSuites.agentq in this same slice; 'install wiring' pins it to the install.ps1 map.
  'agentq priority' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-priority.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land changelog' = @('-File', (Join-Path $PSScriptRoot 'test-land-changelog.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'worktree v2'    = @('-File', (Join-Path $PSScriptRoot 'test-worktree-v2.ps1'), '-Bin', $bin, '-Hooks', $hooks)
  # 2026-11-29: the release slot is ONE worktree shared by every deploy TARGET of a repo (their
  # deploy:<repo>:<target> tickets do not exclude each other), so lease -Role release -Exclusive is what
  # keeps a second deploy from reusing (and resetting) the slot its sibling is running in.
  # RE-REGISTERED 2026-12-02 (agentq consolidation follow-up): both guards are now implemented in
  # `agentq-v2.ps1` - the D5-reuse guard in `Invoke-Lease` (`-and -not $Exclusive`) and the idle-but-ALIVE
  # guard in `New-Lease` (`$exclusiveLive`), so an exclusive lease never reuses a slot this session holds
  # and never takes a slot whose holder pid is still alive. The suite is ALL PASS (13 assertions) since
  # that change, so it is registered here again (and in gateSuites.agentq beside it).
  'release slot exclusive' = @('-File', (Join-Path $PSScriptRoot 'test-release-slot-exclusive.ps1'), '-Bin', $bin, '-Hooks', $hooks)
  'repo-migrate'   = @('-File', (Join-Path $PSScriptRoot 'test-repo-migrate.ps1'), '-Tool', (Join-Path $bin 'repo-migrate.ps1'))
  'guard'          = @('-File', (Join-Path $PSScriptRoot 'test-guard-v2.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'console flash catcher' = @('-File', (Join-Path $PSScriptRoot 'test-console-flash-catcher.ps1'))
  # 2026-12-16 night: the Start-Process side of the console-flash class. The task-action lint ('task
  # actions hidden') already guards scheduled tasks; this one lints every ps/*.ps1 for a bare
  # Start-Process of a console host, which ShellExecute turns into a NEW VISIBLE window even from a
  # hidden parent. Registered here, in gateSuites.agentq and in the install map in one slice.
  'start process hidden' = @('-File', (Join-Path $PSScriptRoot 'test-start-process-hidden.ps1'))
  'jobs'           = @('-File', (Join-Path $PSScriptRoot 'test-jobs.ps1'), '-Bin', $bin, '-Hooks', $hooks)
  # 2026-12-17: "jobs finished recently" - the one-line notice `agentq since`/`status` print for a job
  # that ended while the agent was not looking (lib: Get-JobsFinishedRecently; read-only by design).
  # (temp AGENTQ_HOME, no machine state); registered here AND in the install map in the same slice
  # because 'install wiring' pins the two lists together.
  'jobs since'     = @('-File', (Join-Path $PSScriptRoot 'test-jobs-since.ps1'))
    # 2026-11-25: both prewarm suites were runnable by hand and by NOTHING else - they were in neither this
    # table nor the install map, so no gate ever executed them and a regression in the wake path would have
    # shipped green. Registered here and in install.ps1 in the same slice (the wiring guard pins the two).
    'prewarm verb'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-prewarm-verb.ps1'))
    'prewarm cloud'  = @('-File', (Join-Path $PSScriptRoot 'test-prewarm-cloud.ps1'))
      # 2026-12-17: cloud lane elasticity (autoscaler decision helpers + wiring) and the devcloud ssh wrapper.
      'cloud autoscale' = @('-File', (Join-Path $PSScriptRoot 'test-devcloud-autoscale.ps1'))
      'dev ssh'        = @('-File', (Join-Path $PSScriptRoot 'test-dev-ssh.ps1'))
      # 2026-12-21: dev-vm-provision.ps1 read a ROOT-ARRAY cost-ticket file as zero live entries (the
      # `.approvals` member-enumeration trap) and no suite covered its ticket gate. Synthetic JSON only:
      # the machine ticket file is never read and gcloud is never called. Registered here, in install.ps1,
      # in gateSuites.agentq and in the suite-input map in the same slice.
      'dev vm provision ticket' = @('-File', (Join-Path $PSScriptRoot 'test-dev-vm-provision-ticket.ps1'))
  'cloud place'    = @('-File', (Join-Path $PSScriptRoot 'test-agentq-cloud.ps1'), '-Aq', (Join-Path $stage 'agentq.ps1'))
    # 2026-11-25: a cloud run's log lived only in the job bucket and a terminal buffer, so a gate result was
    # an assertion rather than evidence. Every run now leaves runs/<jobid>.log plus ONE idempotent row in
    # the repo's own run journal (docs/RUNS.md or RUNS.md, its existing columns). No tool argument: the
    # helpers live in bin\agentq-cloud.ps1 and the suite extracts them from it by AST, so the installed tree
    # needs no new file here - only the test itself (install map entry owned by the parent, see the wiring
    # guard's $mapExcept).
    'cloud evidence' = @('-File', (Join-Path $PSScriptRoot 'test-cloud-evidence.ps1'))
  # 2026-11-26: the heal POLICY when a queued job is never claimed - repeated bounded backoff (the old
  # one-shot guard never healed a SECOND failure) and the peer-in-flight guard that stops a reset from
  # rebooting a workspace out from under another agent's run (ws-codai, 2026-11-26: a peer build killed
  # mid-run). Pure helpers, extracted from bin\agentq-cloud.ps1 by AST, so no new file travels to install.
  'cloud heal'     = @('-File', (Join-Path $PSScriptRoot 'test-agentq-cloud-heal.ps1'))
  # 2026-11-25: `-Status -Json`, the read-only document Vitals' Projects tab reads (vitals ADR 0050).
  # The suite runs offline - a `gcloud` shim on PATH answers the reads - so it pins the shape and the
  # "a number that cannot be measured is null, never 0" rule without a network or a real workspace.
  'cloud status'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-cloud-status.ps1'))
  'adaptive+reg'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-adaptive.ps1'))
  'reap terminals' = @('-File', (Join-Path $PSScriptRoot 'test-reap-terminals.ps1'), '-Tool', (Join-Path $bin 'reap-terminals.ps1'))
  'term interrupt' = @('-File', (Join-Path $PSScriptRoot 'test-term-interrupt.ps1'), '-Tool', (Join-Path $bin 'term-interrupt.ps1'))
  # 2026-11-30: a scheduled-task registrar that launches a console host directly flashes a window every
  # tick (codai-track-mirror did). Static lint over the repo's registrars, with a mutation control.
  'task actions hidden' = @('-File', (Join-Path $PSScriptRoot 'test-task-actions-hidden.ps1'))
  'git-autosync'   = @('-File', (Join-Path $PSScriptRoot 'test-git-autosync.ps1'), '-Tool', (Join-Path $bin 'git-autosync.ps1'))
    # 2026-11-26: untracked-only work in a clone was silently neither captured nor refused before a
    # fast-forward, so nothing recorded it anywhere. The suite builds that incident shape, runs the REAL
    # git-autosync.ps1 and carries a MUTATION control against the pre-fix copy - remove the fix and it goes
    # red. It was runnable by hand and by NOTHING else. Registered here and in install.ps1 in the same
    # slice; 'install wiring' pins the two together.
    'autosync wip snapshot' = @('-File', (Join-Path $PSScriptRoot 'test-autosync-wip-snapshot.ps1'))
  # 2026-11-28: the snapshotter's own suite, brought into the repo with its tool. It carries three
  # regression cases for the defects a stale copy of this suite shipped (a `function Git` shadowing `git`
  # so `& git` recurses; `(@(Git ...).Out)[0]` returning a [System.Char]; `git status --porcelain`
  # collapsing a new directory to `?? docs/`), each PROVEN by mutation so a green run cannot be vacuous.
  'wip snapshot'   = @('-File', (Join-Path $PSScriptRoot 'test-wip-snapshot.ps1'), '-Snapshotter', (Join-Path $bin 'wip-snapshot.ps1'))
  'guard shared'   = @('-File', (Join-Path $PSScriptRoot 'test-guard-shared.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  'shared commit'  = @('-File', (Join-Path $PSScriptRoot 'test-agentq-shared-commit.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'guard cloud'    = @('-File', (Join-Path $PSScriptRoot 'test-guard-cloud.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  # 2026-12-03: the owner command-ticket - the ONLY override for a HARD destructive command. Its
  # negative checks (no ticket / wrong command / expired / tampered => still hard-denied) are the
  # point, each pinned by a mutation control. Paired with the install.ps1 map entry in this slice.
  'command ticket' = @('-File', (Join-Path $PSScriptRoot 'test-command-ticket.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  # 2026-11-26: three guard suites were runnable by hand and by NOTHING else - no gate ever executed them,
  # so a hole in the LIVE guard could ship green. Each is registered here and in install.ps1 in the same
  # slice. 'guard forms' tests the forms people actually TYPE against the registered hook; it has caught
  # three real holes, so its cost is paid deliberately rather than by omission. 2026-11-26: it was sharded
  # into six worker processes (54 cases preserved, both mutation checks still load-bearing, the PowerShell
  # 5.1 leg kept) - 141 s serial -> 18 s measured, so it is no longer the critical path of this gate.
  'guard format'   = @('-File', (Join-Path $PSScriptRoot 'test-guard-format.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  # 2026-11-28: the CP437 trap. A PowerShell pipeline that CAPTURES a file's bytes as text decodes them
  # with the console's OEM code page, and writing that back as UTF-8 makes the damage permanent. It
  # reached main inside a landed commit and a diff review did not catch it, because the terminal renders
  # the mojibake with the shapes of the characters it replaced. This suite decodes every source file
  # strictly as UTF-8 and fails on the CP437 render of a UTF-8 lead byte; its fixtures are built from
  # codepoints (so the guard can never be the reason it fails) and its two real-revision arms are
  # mutation controls. Registered here and in install.ps1 in the same slice - 'install wiring' pins them.
  'text encoding'  = @('-File', (Join-Path $PSScriptRoot 'test-text-encoding.ps1'))
  'guard forms'    = @('-File', (Join-Path $PSScriptRoot 'test-guard.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  'deploy guard'   = @('-File', (Join-Path $PSScriptRoot 'test-deploy-guard.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'), '-DeployClean', (Join-Path $hooks 'deploy-clean.ps1'))
  'dev vm guard'   = @('-File', (Join-Path $PSScriptRoot 'test-dev-vm-guard.ps1'), '-Guard', (Join-Path $hooks 'guard-dev-vm.ps1'))
  # ADR 0003 wave 1
  'publish'        = @('-File', (Join-Path $PSScriptRoot 'test-agentq-publish.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'lease3+prep'    = @('-File', (Join-Path $PSScriptRoot 'test-agentq-lease3.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'args'           = @('-File', (Join-Path $PSScriptRoot 'test-agentq-args.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'help'           = @('-File', (Join-Path $PSScriptRoot 'test-agentq-help.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-26: `agentq lesson`/`lessons` - a durable lesson on the SAME journal as `note`.
  'lessons'        = @('-File', (Join-Path $PSScriptRoot 'test-agentq-lessons.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # static guard for the 2026-11-22 class: a script-scope `$null` reset after a real value
  'script scope'   = @('-File', (Join-Path $PSScriptRoot 'test-script-scope.ps1'), '-Ps', $root)
  # 2026-11-22: the WIRING between this table and install.ps1's map. A suite whose tool is not in the
  # map is a suite the INSTALLED gate cannot run (`test-land-default-gate.ps1` was that for a week), and
  # gateSuites.<repo> - the list landGate.<repo> runs - must name real suites that are all installed.
  'install wiring' = @('-File', (Join-Path $PSScriptRoot 'test-install-wiring.ps1'), '-Ps', $root)
  # ADR 0003 wave 2/4
  'land finalize'  = @('-File', (Join-Path $PSScriptRoot 'test-land-finalize.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'post-land hook' = @('-File', (Join-Path $PSScriptRoot 'test-post-land.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land precheck'  = @('-File', (Join-Path $PSScriptRoot 'test-land-precheck.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-27: the sibling the precheck cannot see - a topic whose merge RESOLUTION reverts origin
  # content with no conflict (the `publish/agentq-spawn-round2` incident). Isolated in %TEMP% with its
  # own bare origins; paired with the install.ps1 map entry in this same slice ('install wiring' pins it).
  'land stale base' = @('-File', (Join-Path $PSScriptRoot 'test-land-stale-base.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land noop guard'    = @('-File', (Join-Path $PSScriptRoot 'test-land-noop-guard.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-25: a land releases its source TASK slot at queue time when nothing can be lost (landReleaseSlot).
  'land release slot'  = @('-File', (Join-Path $PSScriptRoot 'test-land-release-slot.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land reclaim'   = @('-File', (Join-Path $PSScriptRoot 'test-land-reclaim.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-28: a NETWORK git verb has no timeout of its own - `git fetch` inside a land sat 10 minutes
  # (2.9 s from another shell) and an earlier one 55 minutes, both holding `land:<repo>` while every
  # other agent waited behind a banner-only job. Proves the wall-clock bound kills a wedged transport,
  # journals it, and lets its caller carry on - and that a healthy fetch is untouched. Deterministic:
  # the wedge is an `ext::` remote whose helper sleeps, so it needs no network.
  'git net timeout' = @('-File', (Join-Path $PSScriptRoot 'test-git-net-timeout.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'job object'     = @('-File', (Join-Path $PSScriptRoot 'test-jobobject.ps1'), '-Bin', $bin)
  # 2026-11-25: (a) a journal write that loses a race must never abort the operation it describes - a
  # sharing violation on journal.jsonl killed a land pre-gate BEFORE its gate had run; (b) the land
  # PRE-gate runs at Normal, like the queued land gate, not the lane default BelowNormal.
  'journal + land priority' = @('-File', (Join-Path $PSScriptRoot 'test-journal-write-race.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'flakes'         = @('-Command', "node '$(Join-Path $PSScriptRoot 'test-flakes.mjs')'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE } else { 'PASS flakes selftest' }")
  'land batch'     = @('-File', (Join-Path $PSScriptRoot 'test-land-batch.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land default gate' = @('-File', (Join-Path $PSScriptRoot 'test-land-default-gate.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'claims'         = @('-File', (Join-Path $PSScriptRoot 'test-agentq-claims.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land flakes'    = @('-File', (Join-Path $PSScriptRoot 'test-land-flakes.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'store'          = @('-Command', "node '$(Join-Path $PSScriptRoot 'test-store.mjs')'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE } else { 'PASS store selftest' }")
  # ADR 0007: git-first + devbox teams
  'devbox tools'   = @('-File', (Join-Path $PSScriptRoot 'test-devbox-tools.ps1'), '-Bin', $bin)
  'devbox teams'   = @('-Command', "python '$(Join-Path $PSScriptRoot 'test-devbox-teams.py')' '$(Join-Path $bin 'devbox-teams.py')' 2>&1; if (`$LASTEXITCODE) { 'FAIL devbox-teams planner'; exit `$LASTEXITCODE } else { 'PASS devbox-teams planner (16)' }")
  'slo'            = @('-Command', "node '$(Join-Path $PSScriptRoot 'test-slo.mjs')'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE } else { 'PASS slo selftest' }")
  # 2026-11-28: OQ-004's SECOND red (probe-bucket share + lost live chats) is a ratchet against the
  # frozen floor in tests\slo-second-red-baseline.json, because a red that lives only in the row's prose
  # is a red nothing enforces. Paired with install.ps1 map entries in this same slice - 'install wiring'
  # pins the two lists, so a suite the installed gate cannot run is impossible.
  'slo second red' = @('-Command', "node '$(Join-Path $PSScriptRoot 'slo-second-red.test.mjs')'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE } else { 'PASS slo second red selftest' }")
  # 2026-11-28 (per-run lane timing): the perf module records every lane run and answers `agentq perf`.
  # The suite drives a REAL `agentq run` against an isolated AGENTQ_HOME, so it needs the LIVE agentq.ps1 -
  # the same shape as 'agentq v2' / 'land changelog'. Paired with the install.ps1 map entries in this same
  # slice: 'install wiring' pins the two lists, so a suite the installed gate cannot run is impossible.
  'perf'           = @('-File', (Join-Path $PSScriptRoot 'test-agentq-perf.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-01: deterministic recipes - the `recipe` verb, its runner (bin\agentq-recipes.ps1) and the
  # recipes/*.json registry. The suite drives the LIVE agentq.ps1 against a SYNTHETIC registry
  # (AGENTQ_RECIPES_DIR), so it never runs the real gate-local. Paired with the install.ps1 map entries and
  # gateSuites.agentq in this same slice; 'install wiring' pins all three lists together.
  'recipes'        = @('-File', (Join-Path $PSScriptRoot 'test-recipes.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-28: the tracker-registry linter had a node:test suite that ONLY vitest ran, so a regression in
  # the door every landing goes through was invisible to the agentq gate. Registered here and in
  # install.ps1's $outMap in this same slice - the path variable is resolved above the table.
  'tracker lint'   = @('-Command', "node '$trackerLint'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE } else { 'PASS tracker lint selftest' }")
  # 2026-11-29: the schema needed its own gate. `spec/tracker.schema.json` governs how EVERY repo's
  # tracker is read, and until this suite existed nothing ran the tool that validates against it - a
  # schema with no consumer always "passes". Paired with the install.ps1 $outMap entries in this same
  # slice (the tool, its suite, the schema and the machine roots), because the installed gate cannot
  # validate without the schema file beside it.
  'tracker schema' = @('-Command', "node '$trackerSchema'; if (`$LASTEXITCODE) { exit `$LASTEXITCODE } else { 'PASS tracker schema selftest' }")
  # 2026-11-28: the resident acceptance check must never measure a live copy that is not this checkout's
  # copy - that is how a fixed verifier "passed" against the old one. The suite drives it with
  # -CheckSource only, so it spawns and kills no host and is safe on any machine.
  'resident freshness' = @('-File', (Join-Path $PSScriptRoot 'test-verify-resident-freshness.ps1'))
  # 2026-11-29: the client's DEADLINE property, proven against a silent peer on its OWN pipe name so the
  # verdict measures the client's budget and not the box (the same installed binary answered case 5 in
  # 4027 ms isolated but 8234/12229 ms while a sibling gate held build:machine). Safe on any machine: the
  # dynamic half reports SKIPPED with its reason when there is no Windows named-pipe client, and the static
  # half pins the contract that makes case 5 meaningful either way. Paired with the install.ps1 map entry
  # in this same slice - 'install wiring' pins the two lists together.
  'resident deadline' = @('-File', (Join-Path $PSScriptRoot 'test-resident-deadline.ps1'))
  # 2026-12-25: hookc's infrastructure errors (and a crashed guard) fail OPEN with a hook-infra-error journal
  # line, while a deliberate deny (exit 2) still denies. Compiles hookc4.c with gcc; SKIPPED without it.
  'hookc infra' = @('-File', (Join-Path $PSScriptRoot 'test-hookc-infra.ps1'))
  # 2026-12-20: the two serial-only suites below sit HERE, ahead of `land pregate`, on purpose. They used
  # to follow it (`lease spawns` after `slot budget`, `install` after `hook reachability`), and a barrier
  # drains the pool first - so the gate sat on `land pregate` (338 s) with 3 of 4 slots empty (measured:
  # every other suite of that wave done by ~18:52, the barrier started at 18:55:24). With no barrier after
  # it, `land pregate` runs beside the rest of the list instead of in front of an empty pool.
  # 2026-11-27: the SPAWN SHAPE of a lease. The 10.33 -> 7.5 spawn/lease cut is invisible to every
  # behavioural test (the slot still ends up right; it just costs two fewer `git` processes), so a
  # `git.cmd` shim on PATH records the calls and pins the shape: a re-lease must run NO `worktree list`
  # and resolve the repo with ONE combined rev-parse. Its second arm is a mutation control, so the
  # shape check is proven to bite the regression it names.
  'lease spawns'   = @('-File', (Join-Path $PSScriptRoot 'test-lease-spawns.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'install'         = @('-File', (Join-Path $PSScriptRoot 'test-install.ps1'), '-Src', $root)
  # ADR 0009 (tracker OQ-*): a suite whose file is not there yet is a SKIP, not a failure
  'lease chat'      = @('-File', (Join-Path $PSScriptRoot 'test-lease-chat.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  'lease liveness' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-lease-liveness.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-20: ONE file, THREE suites. The suite's time is the cost of each `agentq land` (7-10 s,
  # measured), repeated ~40 times in a row: 355 s alone, 77 checks. Its cases fall into three groups that
  # share no state, so each key below runs one group (-Part) in its own TEMP fixture and the pool runs
  # them side by side. Same file, same checks (a + b + c = all), so the install map needs no new entry.
  'land pregate'    = @('-File', (Join-Path $PSScriptRoot 'test-land-pregate.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'), '-Part', 'a')
  'land pregate slots' = @('-File', (Join-Path $PSScriptRoot 'test-land-pregate.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'), '-Part', 'b')
  'land pregate quarantine' = @('-File', (Join-Path $PSScriptRoot 'test-land-pregate.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'), '-Part', 'c')
  # 2026-11-26: the pre-gate fetched only `origin/$Onto`, so on any path that did NOT rent a slot it
  # resolved the topic from whatever the clone had fetched last. Round 7 landed from a slot the session
  # already held, the gate judged a tree 1737 commits behind origin/main and quarantined a healthy topic.
  # The rented-scratch path hid it because Invoke-Lease fetches everything. This suite asserts the only
  # property that cannot be faked: the GATED tree is the tree that LANDED.
  'land pregate stale ref' = @('-File', (Join-Path $PSScriptRoot 'test-land-pregate-stale-ref.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'pregate lease reap' = @('-File', (Join-Path $PSScriptRoot 'test-pregate-lease-reap.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land wait'      = @('-File', (Join-Path $PSScriptRoot 'test-land-wait.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-30: the land pre-gate's RESERVED slot family (role `pregate`, exempt from the session fair
  # share). Measured: 191 of 349 `land-pregate-skipped` in 7 days were slot starvation, and a skipped
  # pre-gate runs the whole 5-40 min gate inside the cap-1 land lock (land:codai p90 1827 s).
  'pregate slot'   = @('-File', (Join-Path $PSScriptRoot 'test-pregate-slot.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-30: WHAT a failed gate/cloud run MEANS - 'red' (the topic) vs 'infra' (the machinery). A gate
  # that never judged the tree used to quarantine the branch for six hours; 1007 of 1062 `cloud-fail` rows
  # carried no reason. Both classifications are pure, so this suite drives the real text.
  'land failure kind' = @('-File', (Join-Path $PSScriptRoot 'test-land-failure-kind.ps1'))
  # 2026-12-25 (P1, ADR 0023): a gate verdict is credited only to the tree its evidence attests (cloud attest +
  # slot integrity), the landExactTree path rule, the HUSKY=0 scrub, and GetNewClosure gates under `& agentq.ps1`.
  'land gate attest' = @('-File', (Join-Path $PSScriptRoot 'test-land-gate-attest.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-25 (F2-agentq, ADR 0024): a pre-commit step deferred to the land gate (os error 448) is journalled with
  # the sha it rode in (commit-hook-deferred); a refused attempt's deferral is never attributed to a later commit.
  'commit hook deferred' = @('-File', (Join-Path $PSScriptRoot 'test-commit-hook-deferred.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-23: the waiter reaps a wedged land holder whose gate is green (land-autoreap) and puts its own
  # ticket back at the HEAD of the queue when its window expires instead of leaving (land-requeue).
  'land reap'      = @('-File', (Join-Path $PSScriptRoot 'test-land-reap.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-24: a successful land reaps its auto-generated `publish/*` SOURCE branch (466 piled up on
  # origin, 201 provably merged); a human-named branch, the target, or the branch a slot is on is kept.
  'land reap branch' = @('-File', (Join-Path $PSScriptRoot 'test-land-reap-branch.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-29 (crash recovery): the GENERIC stalled-holder reaper - the wiring that makes a stall on any
  # resource (commit:/verify:/build:), not only on land:*, self-heal from the waiting side. test-land-reap
  # proves the predicate through a real land waiter (slow, one land run per case); this one covers the call
  # site, the resource generality, the fail-closed guards and the journal shape, with mutations.
  'stalled reap hook' = @('-File', (Join-Path $PSScriptRoot 'test-stalled-reap-hook.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land install'   = @('-File', (Join-Path $PSScriptRoot 'test-land-install.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'admission'       = @('-File', (Join-Path $PSScriptRoot 'test-agentq-admission.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'status readonly' = @('-File', (Join-Path $PSScriptRoot 'test-status-readonly.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # Session identity (2026-11-30): a session key must never be a bare PID. Measured live before this:
  # agents/term-184624.json had shellPid == session and a scheduled task minted term-137708, so every call
  # from a host-less process invented a NEW session (lease, notices and fair-share charged to a ghost).
  'session key'     = @('-File', (Join-Path $PSScriptRoot 'test-session-key.ps1'))
    # 2026-11-29: ONE malformed journal `ts` (a janitor stash stamp) made ParseUtc throw inside
    # Read-Journal and took `status`/`since`/`bump` down fleet-wide. The suite pins the reader guard
    # (skip a bad ts), the writer guard (non-ISO ts -> `stamp` + ISO `ts`) and the janitor field rename.
    'journal ts'     = @('-File', (Join-Path $PSScriptRoot 'test-agentq-journal-ts.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-23: elastic scratch slots (an index beyond the floor needs room) + the resource-derived
  # machine task-slot budget (AGENTQ_TEST_SLOT_BUDGET injects the measurement).
  'slot budget'    = @('-File', (Join-Path $PSScriptRoot 'test-slot-budget.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-27: the MACHINE-WIDE gate bound (`gate:machine`). A heavy land pre-gate used to take only
  # `verify:<repo>` (cap 1 PER REPO), so N repos ran N ~90-fork gates at once - 13 concurrent gates were
  # measured on this machine on 2026-11-26. A capacity bound is easy to write and easy to fake (always
  # return 3, or read the queue's own sticky file, or gate plain builds too), and none of that is caught
  # by the other suites, so this one pins the properties that make it a bound: a heavy verify run HOLDS
  # a gate:machine ticket and takes no build:machine one; at the cap the second heavy gate is refused
  # (exit 3) and raising gateMachineCap admits the SAME command (the discriminating case - with the
  # branch removed it is the one that goes red); gateMachineCap 0 still admits exactly one (the progress
  # guarantee) and a hand-written capacity file of 9 is ignored; a build:machine run is never gated by it.
  # Local-only by design (it spawns pwsh holders and waits on them) - like 'admission', it is NOT in
  # gateSuites.agentq, whose pool must stay timing-stable.
  'gate machine'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-gate-machine.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-21: the release `phase` is the last checkpoint ENTERED, not the step that failed; the display
  # must show `last-phase=` + the run's own `exit=` separately, and the record keeps its `phase` field.
  'release phase honesty' = @('-File', (Join-Path $PSScriptRoot 'test-release-phase-honesty.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'prune'           = @('-File', (Join-Path $PSScriptRoot 'test-agentq-prune.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'doctor'          = @('-File', (Join-Path $PSScriptRoot 'test-agentq-doctor.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'agentq-sync'    = @('-File', (Join-Path $PSScriptRoot 'test-agentq-sync.ps1'), '-Bin', $bin)
  'hook pre'        = @('-File', (Join-Path $PSScriptRoot 'test-hook-pre.ps1'), '-Hooks', $hooks)
    # 2026-11-28: every ps/hooks/*.ps1 (top level) must be REACHED - named in the dispatcher
    # (hook-pre.ps1), the harness registration (codai-hooks.json, when present) or the install map
    # (install.ps1). A hook file added to ps/hooks/ and wired nowhere (the reported nudge-parallel.ps1)
    # shipped unreached for months because nothing checked. Paired with the gateSuites.agentq entry in
    # bin\agentq-config.json; the install.ps1 map entry is what 'install wiring' also requires.
    'hook reachability' = @('-File', (Join-Path $PSScriptRoot 'test-hook-reachability.ps1'))
  # 2026-11-21 (ADR 0014): take-over + `recover` safety net, the commit/push split (D1), the
  # per-session fair share of a resource (D4). Without these lines the suites existed and never ran.
  'recover'         = @('-File', (Join-Path $PSScriptRoot 'test-agentq-recover.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-26 (queue-time slice): the three suites behind it. Each is registered here AND in install.ps1
  # in the same slice - 'install wiring' pins the two lists, so a suite the installed gate cannot run is
  # impossible by construction.
  #  - land capacity: two lands at once behind `landCapacity` (default 1 = unchanged) with the merge/push
  #    phase still serialised by a bounded per-repo mutex, which REFUSES instead of deadlocking.
  'land capacity'   = @('-File', (Join-Path $PSScriptRoot 'test-land-capacity.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  #  - slot takeover chat: a take-over is announced per CHAT, not per session, so a sibling chat of the
  #    same session can no longer reset a slot over another chat's unsaved work in silence.
  'takeover chat'   = @('-File', (Join-Path $PSScriptRoot 'test-slot-takeover-chat.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  #  - lease fresh work: an unleased task slot with fresh unsaved work is never handed out (B2: quarantined).
  'lease fresh work' = @('-File', (Join-Path $PSScriptRoot 'test-lease-fresh-work.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'), '-Guard', (Join-Path $hooks 'guard-tooluse.ps1'))
  # 2026-12-24 (ADR 0017, the agentq reliability fixes B1-B6): each suite is red on the engine before its fix.
  #  - lease session liveness (B1): a dead owner PID is not a dead holder - a lease follows its holder SESSION.
  #  - slot quarantine (B2): a dirty slot whose lease ended under its holder is never handed to a new lease.
  #  - land topic ref (B3): land resolves local vs origin/<topic> by ancestry, refuses a divergence (exit 5) and an
  #    empty land of a published topic.
  #  - land share lock (B4): the land slot is exempt from the share, the lock is not taken while a live land holds
  #    the slot, and the slot wait inside the lock is bounded and heart-beaten.
  #  - land holder reap (B4 extension, B4c): a holder whose gate or push is running is never reaped as STALLED or
  #    FUTILE, and a reaped holder stops before the push.
  #  - land batch faults (B5, B6): an environment push failure is exit 12 (never a conflict), a restricted holder
  #    absorbs no toolchain topic, and a stale-base member alone is refused while the batch lands.
  'lease session liveness' = @('-File', (Join-Path $PSScriptRoot 'test-lease-session-liveness.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'slot quarantine' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-slot-quarantine.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land topic ref'  = @('-File', (Join-Path $PSScriptRoot 'test-land-topic-ref.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land share lock' = @('-File', (Join-Path $PSScriptRoot 'test-land-share-lock.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land holder reap' = @('-File', (Join-Path $PSScriptRoot 'test-land-holder-reap.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'land batch faults' = @('-File', (Join-Path $PSScriptRoot 'test-land-batch-faults.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-25 (ADR 0017 addendum, P1): a lease survives an app restart - the app's own session events and a
  # restart grace keep an app session's lease alive after its owner pid died - and a chat id can no longer move an
  # app session's slot to another session (the 23:03:08Z D7 hand-back, reproduced).
  'restart liveness' = @('-File', (Join-Path $PSScriptRoot 'test-lease-restart-liveness.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-24 (ADR 0018, P0): worktree.ps1 prune/migrate/relocate/remove never touch a Copilot app session's
  # worktree (a path under copilot-worktrees / CopilotCodingHome), and the hourly prune task runs its destructive
  # steps only with worktreePruneTask: true (otherwise a -WhatIf dry run) while its housekeeping always runs.
  'worktree app guard' = @('-File', (Join-Path $PSScriptRoot 'test-worktree-app-guard.ps1'), '-Bin', $bin)
  # 2026-12-24 (ADR 0019): the gate cache - a land pays one gate verdict for its suite inputs, not three.
  'gate cache'      = @('-File', (Join-Path $PSScriptRoot 'test-gate-cache.ps1'), '-Bin', $bin)
  #  - args comma: `pwsh -File agentq.ps1 -Repo a,b` binds ONE comma-containing string, so a filter built
  #    from it matches nothing and reads as "no such work"; the single-value parameters now refuse it.
  'args comma'      = @('-File', (Join-Path $PSScriptRoot 'test-agentq-args-comma.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-28 (tracking/resume slice): the module's suite dot-sources ps/bin/agentq-trackers.ps1 and
  # compares it BYTE-FOR-BYTE with `node tools/track.mjs` (so a reimplementation cannot pass), and the
  # hook's suite pins the plan injection on a new user prompt. Both are mapped in install.ps1 in the same
  # slice - 'install wiring' pins the two lists, so a suite the installed gate cannot run is impossible.
  'trackers'        = @('-File', (Join-Path $PSScriptRoot 'test-agentq-trackers.ps1'))
  'resume hook'     = @('-File', (Join-Path $PSScriptRoot 'test-user-prompt-resume.ps1'))
  'commit fast'     = @('-File', (Join-Path $PSScriptRoot 'test-agentq-commit-fast.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  'fair share'      = @('-File', (Join-Path $PSScriptRoot 'test-agentq-fairshare.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-25: a land holder's in-lock gate is admitted before every pre-gate on verify:<repo> - starvation promotion
  # and fair share both used to put it behind them (coordinator ba444d3f; land:codai held 54 min on its own gate).
  'verify in-lock first' = @('-File', (Join-Path $PSScriptRoot 'test-verify-inlock-first.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-12-25 (ADR 0021, option (a)): cloud land gates get their own verify:<repo> pool, sized by the live devcloud
  # fleet (-ListLive + 1); local gates keep the sticky capacity. Before: every codai land gate shared capacity 1.
  'verify cloud pool' = @('-File', (Join-Path $PSScriptRoot 'test-verify-cloud-pool.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-26 (D5, ADR 0014): the slot-side twin of the queue's fair share - REUSE BEFORE RENTING a clean
  # same-role slot of this session, plus a per-session cap while another live session holds a slot. The
  # symptom it fixes: ONE VS Code window is ONE session, so every terminal and subagent shared one id and
  # that session held 4 slots while other windows starved. Without this line the suite existed and never ran.
  'agentq slot share' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-slotshare.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-26 (owner-ticked wave 20): three suites existed and ran nowhere. Registered here AND in
  # install.ps1 in the same slice - 'install wiring' pins the two lists together.
  #  - gate input selection: the gate runs only the suites whose declared inputs changed. The danger of any
  #    input-based selection is skipping a suite that SHOULD have run, so the suite pins both directions and
  #    every uncertainty (missing base, git error, unmodellable glob) as RUN. A wrong map costs time, never
  #    coverage. Measured on the real range HEAD~2..HEAD~1: run=27 skip=8.
  #  - agentq timings: reads the gate logs back into an ordered per-suite wall-time table, so 'which suite is
  #    the critical path' is a measurement. It found the numbers were never read by anything.
  #  - agentq reclaim: the proof-based slot reclaim verb. DEFAULT IS REPORT-ONLY, a live/dirty/unpushed slot
  #    is never released, and a release goes through `unlease` (backup-first, fail-closed).
  'gate input selection' = @('-File', (Join-Path $PSScriptRoot 'test-gate-input-selection.ps1'))
  'agentq timings'  = @('-File', (Join-Path $PSScriptRoot 'test-agentq-timings.ps1'))
  'agentq reclaim'  = @('-File', (Join-Path $PSScriptRoot 'test-agentq-reclaim.ps1'))
  # 2026-11-28 (round 4): sat-report.ps1's classifier suite existed and ran NOWHERE - it was in neither
  # this map nor install.ps1's, so the verb-coverage assertions that came with the per-verb ledger could
  # never fail. The load-bearing case is a null startMs ("no measurement") that must never be read as 0,
  # which would turn an unmeasured call into a resident-host hit.
  'sat report'      = @('-File', (Join-Path $PSScriptRoot 'test-sat-report.ps1'))
  #  - agentq approve: the edit-ticket approval path. Hermetic: AGENTQ_HOME in a temp dir, the human
  #    replaced by a stub window script and the mint by a stub ticket script, plus a mutation check on the
  #    verdict comparison - so an undetected regression there cannot pass as green.
  'agentq approve' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-approve.ps1'))
  # 2026-11-21: Invoke-Run runs the child at the resolved repo root when the caller is OUTSIDE it (the
  # "a brand-new slot starts hollow" install trap, commit 37fdf67) and keeps the caller's nested cwd
  # when INSIDE. Without this line the suite existed and never ran.
  'cwd'             = @('-File', (Join-Path $PSScriptRoot 'test-agentq-cwd.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-21: `run-build.ps1 -Class web|scripts` - the second build RESOURCE for script-only builds.
  # Drives the REAL hooks/run-build.ps1 through -Plan and a fake agentq, so it takes no build:* ticket.
  'build class'     = @('-File', (Join-Path $PSScriptRoot 'test-build-class.ps1'), '-RunBuild', (Join-Path $hooks 'run-build.ps1'))
  # 2026-11-26: the cloud-aware half of run-build (forwarding the placement as `-Where`, and NOT marking a
  # cloud-bound run WEDGED). Also drives the REAL hooks/run-build.ps1 with a fake agentq (no build ticket).
  # Registered here AND in install.ps1's map in the same slice - 'install wiring' pins the two.
  'runbuild cloud aware' = @('-File', (Join-Path $PSScriptRoot 'test-runbuild-cloud-aware.ps1'), '-RunBuild', (Join-Path $hooks 'run-build.ps1'))
  # 2026-11-26: placement + propose while the machine is SATURATED (auto->cloud, and propose must not offer
  # a burst that admission would refuse). Offline: faked load probe + cloud stub. Paired with the map entry.
  'saturated placement' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-saturated-placement.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
    # 2026-11-26: the placement RULE a gate wrapper is judged by (bin\agentq-v2.ps1 Get-GateRunWhere), so
    # the pwsh-stays-local rule and its replacement in Invoke-GateRun are pinned, not just the outcomes.
    # Paired with the install.ps1 map entry in this same slice - 'install wiring' pins the two.
    'gate where'      = @('-File', (Join-Path $PSScriptRoot 'test-gate-where-placement.ps1'), '-V2', (Join-Path $bin 'agentq-v2.ps1'))
  # 2026-11-21: the gate itself runs as a registered BACKGROUND JOB (bin\run-tests-job.ps1). The reaper
  # closed this gate's terminal mid-run - 24 of 45 suites green, a free shell, nothing installed. The
  # suite drives the real wrapper + job-start + wait-job and pins exit 0/1/2/3/4 and the foreground path.
  'tests job'       = @('-File', (Join-Path $PSScriptRoot 'test-run-tests-job.ps1'), '-Bin', $bin)
  # 2026-11-22: the fleet-wide build-artefact cleaner. Its liveness gate must cross-check the
  # `agentq status -All -Json` lease list AND the per-slot lease files, skip a slot either marks in
  # use, and fail SAFE (say `live NOT DETERMINED` + skip slot output) when the coord dir is unreadable.
  'clean artifacts' = @('-File', (Join-Path $PSScriptRoot 'test-clean-build-artifacts.ps1'), '-Tool', (Join-Path $bin 'clean-build-artifacts.ps1'))
  # 2026-11-27: the litter sweeper (codai-stray-reaper, nightly at 04:50) was live-only in ~\.copilot\bin -
  # a reinstall could not restore it and no gate could reach it. It is now a tracked artefact with this
  # suite, which pins its $tempDirRules array (the hand-added 12h/24h family patterns AND their anchors, so
  # `agentq-cloud-prod` is never reaped) and its task name / log path against the live copy. Paired with the
  # install.ps1 map entry in this same slice - 'install wiring' pins the two together.
  'stray reaper'   = @('-File', (Join-Path $PSScriptRoot 'test-stray-reaper.ps1'), '-Tool', (Join-Path $bin 'stray-reaper.ps1'))
  # 2026-12-05: the content-deduplicated git archive the reaper saves agent work into BEFORE deleting it
  # (ADR 0015). Hermetic: points AGENTQ_WORK_ARCHIVE at a temp bare repo and round-trips save/list/restore.
  'work archive'   = @('-File', (Join-Path $PSScriptRoot 'test-work-archive.ps1'), '-Tool', (Join-Path $bin 'work-archive.ps1'))
  # 2026-11-22: the shared-clone janitor. It builds throwaway bare origins + clones under %TEMP% and
  # drives the REAL agentq publish, with the log/backup/coord roots and AGENTQ_HOME/AGENTQ_CONFIG all
  # redirected into the scratch dir, so nothing touches a real shared clone. Dry-run by default; the
  # -Apply scenario throws an unowned dirty set at it and proves the publish + path-scoped clean.
  'shared janitor'  = @('-File', (Join-Path $PSScriptRoot 'test-shared-clone-janitor.ps1'), '-Tool', (Join-Path $bin 'shared-clone-janitor.ps1'), '-Agentq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-23: `bump` accepted no target selector and its bare form matched tickets by SESSION - a
  # waiter running `agentq bump -By 20` raised TWO OTHER sessions' tickets, and `status` never printed
  # its own ticket id so it could not target one. The fix (mutually exclusive -Id|-Session, the id
  # always reported, the `== MINE session` line) is pinned here; the matching install.ps1 map entry is
  # checked by 'install wiring' - a suite in this table but not in the map never reaches the gate.
  'bump selector'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-bump.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-24: a worktree whose gitdir is gone (no valid HEAD) made `Backup-Slot` throw on EVERY sweep -
  # the lease stayed, so the same lost worktree was journalled as `lease-expire-failed` again on each tick
  # (lostWorkIncidents grew forever) and the useless slot never left the pool. It is now ORPHANED once:
  # moved under `<wtroot>\_orphans\<repo>-<slot>-<stamp>` with a MOVED.txt naming repo/slot/leaseId/session
  # + the backup error, lease released, every file kept. The second half of the suite pins the trigger as
  # NOT widened: every OTHER backup failure still fails closed, keeps the lease and stays visible.
  'orphan broken slot' = @('-File', (Join-Path $PSScriptRoot 'test-agentq-orphan-broken-slot.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-25: agentq had NO directed channel between live agents - `note` is a broadcast journal line
  # under a repo, `feedback` is the tool's own (owner-facing) inbox and `eval` is a read-only preemption
  # verdict, so "the other agent is editing this file" had no home. ask/reply/inbox add one, addressed by
  # session / repo / slot / any, with a throttled delivery notice on the next verb, because an unread
  # question is the same as no question. The suite pins that "asked nobody" is REPORTED (reachability is
  # counted, not assumed), that the thread reopens when the asker replies, and that an unreadable -To is
  # exit 2 with a fixable message instead of a message nobody will ever read.
  'agent msgs'      = @('-File', (Join-Path $PSScriptRoot 'test-agentq-msgs.ps1'), '-Aq', (Join-Path $bin 'agentq.ps1'))
  # 2026-11-25: the anti-regression ratchet for POOL-delegating land gates. Every landGate.<repo> in
  # bin/agentq-config.json must name a pool wrapper (ps|scripts|infra/devcloud/, tool/*cloud*) or be in
  # tests/land-gate-pool.allow.json with a reason - so a new repo cannot quietly land an expensive local
  # command on this workstation the way agentq's own gate did (2160 s, 26 suites). Paired with the
  # install.ps1 map entry in this same commit - 'install wiring' pins the two.
  'land gate pool'  = @('-File', (Join-Path $PSScriptRoot 'test-land-gate-pool.ps1'))
  # 2026-11-29: the two STATIC guards of the gate list itself. 'gate suites exist' proves every name in
  # gateSuites.agentq resolves, through this table, to a file that exists - a name with no entry, or an
  # entry whose script is gone, is a DEAD GATE the land gate believes it runs (2026-11-28: a name in the
  # table with the file missing from the pool list). 'install drift' proves the LIVE ~\.copilot tree is
  # this checkout (DRIFT exits 1; MISSING is reported, never failed). Paired with the install.ps1 map
  # entries in the same slice - 'install wiring' pins the two lists, so an installed gate can run both.
  'gate suites exist' = @('-File', (Join-Path $PSScriptRoot 'test-gate-suites-exist.ps1'))
  'install drift'   = @('-File', (Join-Path $PSScriptRoot 'test-install-drift.ps1'))
  # 2026-12-19: twelve suites that pass were registered NOWHERE, so no gate ran them. Among them was every
  # hook suite the harness depends on. The Stop classifier then shipped five reasons whose ```text fence
  # rendered as "`<TAB>ext". Its own suite would have caught that, but nobody started it. The hook suites
  # get -HookRoot because each one defaults to its own folder, which is hooks\ only once installed.
  'stop hook'       = @('-File', (Join-Path $PSScriptRoot 'test-no-permission-stop.ps1'), '-HookRoot', $hooks)
  'hook stop'       = @('-File', (Join-Path $PSScriptRoot 'test-hook-stop.ps1'), '-HookRoot', $hooks)
  'hook post'       = @('-File', (Join-Path $PSScriptRoot 'test-hook-post.ps1'), '-HookRoot', $hooks)
  'post edit verify' = @('-File', (Join-Path $PSScriptRoot 'test-post-edit-verify.ps1'), '-HookRoot', $hooks)
  'guard ask closing' = @('-File', (Join-Path $PSScriptRoot 'test-guard-ask-closing.ps1'), '-HookRoot', $hooks)
  'research latch'  = @('-File', (Join-Path $hooks 'test-research-continue.ps1'))
  'cloud prewake'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-cloud-prewake.ps1'))
  'dead takeover'   = @('-File', (Join-Path $PSScriptRoot 'test-agentq-dead-takeover.ps1'))
  'proposals'       = @('-File', (Join-Path $PSScriptRoot 'test-agentq-proposals.ps1'))
  'breakable liveness' = @('-File', (Join-Path $PSScriptRoot 'test-breakable-liveness.ps1'))
  'build orphan lock' = @('-File', (Join-Path $PSScriptRoot 'test-build-orphan-lock.ps1'))
  'cloud queue report' = @('-File', (Join-Path $PSScriptRoot 'test-cloud-queue-report.ps1'))
  # 2026-12-24: the ephemeral Azure pool - the estate's pure helpers (the node's cloud-init round trip, cells
  # within quota, the dedicated-subscription gate, the sweep) and the client's Azure node state (never woken,
  # healed or suspended). Registered here, in install.ps1, in gateSuites.agentq and in the suite-input map.
  'azure estate'    = @('-File', (Join-Path $PSScriptRoot 'test-azure-estate.ps1'))
  'cloud azure'     = @('-File', (Join-Path $PSScriptRoot 'test-agentq-cloud-azure.ps1'))
  # 2026-12-19: the AXIOM daemon keeper exited 0 in silence while the gate was dead for days, and it
  # killed whatever process reused a dead daemon's pid. The suite runs the real script in a sandbox.
  'axiom ensure'    = @('-File', (Join-Path $PSScriptRoot 'test-axiom-daemon-ensure.ps1'))
}
$names = @($suites.Keys)
# -RepoSuites: the suites THIS repo's gate runs, from bin/agentq-config.json -> gateSuites.<repo>
# (env AGENTQ_CONFIG overrides the path, exactly as in every other consumer). One home for the list, so
# a landGate or an install gate NAMES it instead of repeating 16 suite names that then drift apart -
# owner 2026-11-22: the list lived only in an agent's scratch script. Loud on every failure mode: a
# missing key, an unparseable config or a name that is not a suite here exits 2, never a silent
# run-everything (an empty -Only means "all", which is the expensive wrong answer).
if ($RepoSuites) {
  $cfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $root 'bin\agentq-config.json' }
  if (-not (Test-Path -LiteralPath $cfgPath)) { Write-Host "run-all: -RepoSuites: no config at $cfgPath"; exit 2 }
  $cfgObj = $null
  try { $cfgObj = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json -AsHashtable } catch { Write-Host "run-all: -RepoSuites: cannot parse $($cfgPath): $($_.Exception.Message)"; exit 2 }
  # The repo NAME, not the directory leaf: agentq's Get-RepoInfo and run-build's Get-RepoLeafName both
  # take the leaf of the parent of the git COMMON dir, so a leased slot (E:\gh\.wt\agentq\task-1) names
  # the same repo as the main clone. A plain directory leaf would look up gateSuites.task-1 and refuse -
  # and the land gate runs in exactly such a slot.
  $top = Split-Path -Parent $root
  $repoKey = ''
  $common = "$(& git -C $top rev-parse --path-format=absolute --git-common-dir 2>$null)".Trim()
  if ($LASTEXITCODE -eq 0 -and $common -and (Test-Path -LiteralPath $common)) { $repoKey = Split-Path (Split-Path ($common -replace '/', '\') -Parent) -Leaf }
  if (-not $repoKey) { $repoKey = Split-Path -Leaf $top }
  $gs = if ($cfgObj -is [Collections.IDictionary] -and $cfgObj.ContainsKey('gateSuites')) { $cfgObj['gateSuites'] } else { $null }
  # NOTE: do NOT call any of these `$list` - variables are case-insensitive, so `$list` IS the -List
  # switch parameter, and assigning an array to it throws "Boolean parameters accept only Boolean
  # values". Cost one debugging round on 2026-11-22; the same shape as the clobber class the
  # `script scope` suite guards, but a parameter collision instead of a `$null` reset.
  $gateList = if ($gs -is [Collections.IDictionary] -and $gs.ContainsKey($repoKey)) { @($gs[$repoKey] | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) } else { @() }
  if (-not $gateList.Count) { Write-Host "run-all: -RepoSuites: no gateSuites.$repoKey in $cfgPath - add the list there (or pass -Only '<names>')"; exit 2 }
  $known = @{}; foreach ($n in $names) { $known[$n.ToLowerInvariant()] = $true }
  $unknown = @($gateList | Where-Object { -not $known.ContainsKey("$_".ToLowerInvariant()) })
  if ($unknown.Count) { Write-Host "run-all: -RepoSuites: gateSuites.$repoKey names no suite here: $($unknown -join ', ')"; Write-Host "valid names: $($names -join ', ')"; exit 2 }
  $Only = $gateList
}
if ($List) { if ($Only) { $Only | ForEach-Object { Write-Host $_ } } else { $names | ForEach-Object { Write-Host $_ } }; exit 0 }

# ---- the green record: hash of ps/ + the PowerShell build (a full green run writes it, install.ps1 reads it)
# $root is ps/ (test paths are relative to it); the record lives at the REPO root, outside the hashed tree.
$repoRoot = Split-Path -Parent $root
$greenFile = Join-Path $repoRoot '.copilot-tmp\last-green.json'
function Get-SourceHash {
  $lines = @(Get-ChildItem $root -Recurse -File |
    Where-Object { $_.Extension -ne '.log' -and $_.FullName -notmatch '\\\.copilot-tmp\\' } |
    Sort-Object FullName |
    ForEach-Object { "$($_.FullName.Substring($repoRoot.Length))=$(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256 | Select-Object -ExpandProperty Hash)" })
  $txt = ($lines -join "`n") + "`npsver=$($PSVersionTable.PSVersion)"
  $bytes = [Text.Encoding]::UTF8.GetBytes($txt)
  "sha256:" + [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '').Substring(0, 32).ToLowerInvariant()
}
function Read-GreenRecord { if (Test-Path -LiteralPath $greenFile) { try { Get-Content -LiteralPath $greenFile -Raw | ConvertFrom-Json -AsHashtable } catch { $null } } else { $null } }
if ($LastGreen) {
  $g = Read-GreenRecord
  if (-not $g) { Write-Host "run-all: no green record at $greenFile"; exit 1 }
  $now = Get-SourceHash
  Write-Host "last green full run: $($g.at)  $($g.suites) suites  $($g.sec) sec  psver $($g.psver)"
  Write-Host "  recorded hash $($g.hash)"
  Write-Host "  current  hash $now"
  if ($g.hash -eq $now) { Write-Host '  -> MATCH: ps/ is byte-identical to the tree that passed'; exit 0 }
  Write-Host '  -> DIFFERS: ps/ changed since that run'; exit 1
}

# ---- selection: -Only / -Skip / AGENTQ_TEST_SKIP (an unknown name is an error, never a silent no-op)
$canon = @{}; foreach ($n in $names) { $canon[$n] = $n }
function Resolve-SuiteNames([string]$What, [string[]]$Values) {
  $ok = @(); $unknown = @()
  foreach ($n in @($Values | Where-Object { $_ } | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
    if ($canon.ContainsKey($n)) { $ok += $canon[$n] } else { $unknown += $n }
  }
  if ($unknown) { Write-Host "run-all: unknown suite name(s) in ${What}: $($unknown -join ', ')"; Write-Host "valid names: $($names -join ', ')"; exit 2 }
  $ok
}
$onlyNames = @(Resolve-SuiteNames '-Only' $Only)
$skipWhy = @{}
foreach ($n in @(Resolve-SuiteNames 'AGENTQ_TEST_SKIP' @($env:AGENTQ_TEST_SKIP))) { $skipWhy[$n] = 'AGENTQ_TEST_SKIP' }
foreach ($n in @(Resolve-SuiteNames '-Skip' $Skip)) { $skipWhy[$n] = '-Skip' }
$selected = if ($onlyNames.Count) { @($names | Where-Object { $onlyNames -contains $_ }) } else { $names }

# ---- -LogDir / -TimeoutMin: the suite runs under cmd.exe with stdout+stderr redirected to a FILE, and
# only the process is waited for. Waiting on a pipe instead never returns when a suite leaves a
# background process holding the inherited handle. The file is read after the process has exited.
# PORTABILITY (2026-12-15): this used to be cmd.exe-only, which quietly made the agentq gate a
# WINDOWS-ONLY gate. `-Parallel` (what the pool runs) goes through Start-Logged, so on a LINUX workspace
# every one of the 70 suites failed with "could not start the suite: ... 'cmd.exe' with working directory
# '/work/agentq'. No such file or directory" in 1.1 s - measured on ws-codai, while ws-agentq (a Windows
# workspace) ran the same list fine. That is a real single point of failure: the gate could only ever run
# on the one Windows VM, so a dead ws-agentq failed every land. The shell, the kill and the cleanup now
# follow the platform.
# $IsWindows is a PowerShell 7 automatic variable; 5.1 (which only runs on Windows) has no such variable,
# so testing it alone would read Windows as "not Windows" there. Resolve once, explicitly.
$isWin = if ($PSVersionTable.PSEdition -eq 'Core') { [bool]$IsWindows } else { $true }
function ConvertTo-CmdArg([string]$Text) {
  if ($Text -match '["%]') { throw "argument not supported with -LogDir/-TimeoutMin (double quote or percent sign): $Text" }
  '"' + ($Text -replace '(\\+)$', '$1$1') + '"'
}
# POSIX single-quoting: the only character that needs care inside '...' is the quote itself.
function ConvertTo-ShArg([string]$Text) { "'" + ("$Text" -replace "'", "'\''") + "'" }
function Start-Logged([string]$Exe, [string[]]$Argv, [string]$Log) {
  $psi = [Diagnostics.ProcessStartInfo]::new()
  if ($isWin) {
    $line = (@($Exe) + $Argv | ForEach-Object { ConvertTo-CmdArg $_ }) -join ' '
    $psi.FileName = if ($env:ComSpec) { $env:ComSpec } else { 'cmd.exe' }
    $psi.Arguments = '/d /s /c "' + $line + ' > ' + (ConvertTo-CmdArg $Log) + ' 2>&1 < NUL"'
  } else {
    # ArgumentList, NOT Arguments: on Unix .NET RE-TOKENISES the Arguments string before exec, so a
    # carefully built `'/bin/sh -c 'quoted''` reaches sh with the escaping already mangled - measured
    # 2026-12-15 as `'\''-NoProfile'\'': 1: Syntax error: Unterminated quoted string` for every suite.
    # ArgumentList hands each element to execve verbatim, so the script below is quoted exactly once.
    $line = (@($Exe) + $Argv | ForEach-Object { ConvertTo-ShArg $_ }) -join ' '
    $psi.FileName = '/bin/sh'
    $psi.ArgumentList.Add('-c')
    $psi.ArgumentList.Add("$line > " + (ConvertTo-ShArg $Log) + ' 2>&1 </dev/null')
  }
  $psi.UseShellExecute = $false
  [Diagnostics.Process]::Start($psi)
}
function Stop-Logged($Proc) {
  if ($isWin) { & taskkill.exe /T /F /PID $Proc.Id 2>&1 | Out-Null; return }
  # Killing the direct child is not enough: a suite spawns pwsh -> node -> a toolchain, so signal the
  # GROUP when there is one and always signal the child as the backstop.
  & /bin/sh -c "kill -KILL -$($Proc.Id) 2>/dev/null; kill -KILL $($Proc.Id) 2>/dev/null" 2>&1 | Out-Null
}
function Wait-Logged($Proc, [int]$TimeoutSec) {
  $timedOut = $false
  if ($TimeoutSec -gt 0) {
    if (-not $Proc.WaitForExit([int][math]::Min([int]::MaxValue, [long]$TimeoutSec * 1000))) {
      $timedOut = $true
      Stop-Logged $Proc
      $null = $Proc.WaitForExit(15000)
    }
  } else { $Proc.WaitForExit() }
  [pscustomobject]@{ Code = $(if ($Proc.HasExited) { $Proc.ExitCode } else { -1 }); TimedOut = $timedOut }
}
function Invoke-Logged([string]$Exe, [string[]]$Argv, [string]$Log, [int]$TimeoutSec) {
  Wait-Logged (Start-Logged $Exe $Argv $Log) $TimeoutSec
}
# start a suite without waiting for it (the -Parallel pool) and finish/report it later
function Start-Suite([string]$Name, [string[]]$Argv, [string]$Log) {
  # T0/T1 are ABSOLUTE clock stamps (HH:mm:ss), added 2026-12-16 because `sec=` alone cannot be trusted
  # under -Parallel: every suite in a wave starts together, so three of them can print the same wall-clock
  # number (measured: `install drift`, `shared janitor` and `gate suites exist` all printed sec=334 in one
  # run) and a reader then attributes the pool's drain time to each of them. With the two stamps the
  # OVERLAP is visible: a suite whose [t0,t1] stands alone is its own cost, and one that shares its window
  # with three others is contention. That is what makes a parallel run usable as a per-suite profile
  # without paying for a serial re-run.
  [pscustomobject]@{ Name = $Name; Log = $Log; Sw = [Diagnostics.Stopwatch]::StartNew(); T0 = (Get-Date).ToString('HH:mm:ss'); TimeoutSec = (Get-SuiteTimeoutSec $Name); TimedOut = $false
    Proc = (Start-Logged $pwshExe $Argv $Log) }
}
function Complete-Suite($Job) {
  $r = Wait-Logged $Job.Proc $Job.TimeoutSec
  [pscustomobject]@{ Name = $Job.Name; Log = $Job.Log; Sec = [int][math]::Round($Job.Sw.Elapsed.TotalSeconds)
    T0 = "$($Job.T0)"; T1 = (Get-Date).ToString('HH:mm:ss')
    Code = $r.Code; TimedOut = ($r.TimedOut -or $Job.TimedOut) }
}
# one result line per suite (+ FAIL lines, + the tail of the log when a suite died without a FAIL line)
function Report-Suite([string]$Name, [int]$Code, [bool]$TimedOut, [int]$Sec, [string[]]$Lines, [string]$LogPath, [string]$T0 = '', [string]$T1 = '') {
  # ADR 0019 D2: remember how long each suite took, so the next pooled run can start the longest first. Saved
  # as each suite finishes, so an interrupted run still informs the next one.
  if ($null -ne $script:SuiteSecs -and $Name) { $script:SuiteSecs[$Name] = $Sec; Save-SuiteSecs }
  # A process that never INITIALISED is not a verdict about the code (see the RETRY block at the end of the
  # run): 0xC0000142 STATUS_DLL_INIT_FAILED / 0xC0000140 is what the box returns when it cannot create the
  # process at all. Remember the name so the suite can be re-run serially after the pool drains.
  if ($Code -in @(-1073741502, 3221225794, -1073741504, 3221225792)) { $script:initFailSig[$Name] = $Code }
  # 2026-12-17: a `FAIL <name> <detail>` whose DETAIL contains newlines (the usual shape: a command's
  # multi-line output pasted into the detail) continues on the FOLLOWING lines, and the plain line filter
  # kept only the first one. Measured in a land gate: the report showed
  # `FAIL 5 blob == what git add would store publish: fba4c505a7e0 ... (1 file(s))` and dropped the next
  # line, which carried the ` blob=... expect=...` tail that NAMES the two hashes the check compares - and
  # the per-suite log that still had it is deleted with the stage dir at the end of a `-RepoSuites` run, so
  # the failing values were unrecoverable. Glue the continuation onto the FAIL line: a check's detail can
  # only end at the next check result line (PASS/FAIL/ok), so nothing else can be swallowed and a `grep FAIL`
  # over the gate log now carries the values.
  $fails = @()
  for ($i = 0; $i -lt $Lines.Count; $i++) {
    # CASE-SENSITIVE on purpose (2026-12-17): the suite conventions are `PASS <name>` / `FAIL <name>`
    # in UPPERCASE for a check result, and `pass=N` / `fail=N` in lowercase for the suite's own final
    # summary. A case-insensitive match therefore counted the suite's own `fail=0` summary line as a
    # failure - measured in a land gate: `gate suites exist exit=0 pass=75 fail=1` and
    # `git net timeout exit=0 pass=21 fail=1`, both green alone, with a bogus indented `fail=0` block
    # printed under them. `-cnotmatch` keeps every real check line and drops the summary line.
    if ("$($Lines[$i])" -cnotmatch '^\s*(FAIL)\b') { continue }
    $block = "$($Lines[$i])".TrimEnd()
    for ($j = $i + 1; $j -lt $Lines.Count; $j++) {
      if (("$($Lines[$j])" -cmatch '^\s*(PASS|FAIL)\b') -or ("$($Lines[$j])" -match '^\s*ok\b')) { break }
      if ("$($Lines[$j])".Trim()) { $block += ' | ' + "$($Lines[$j])".Trim() }
    }
    $fails += $block
  }
  # A WORKER that died is not a verdict either. A suite may shard itself into worker processes (guard format
  # runs one worker per group) and then reports `FAIL group <name> exited non-zero` with no output from the
  # worker at all - measured 2026-12-17: 4 checks of the `post` group red in the pooled gate while the same
  # suite is 61/61 checks green alone, and the orchestrator's own retry had already crashed once. Record it
  # like the init-fail signature: one serial re-run after the pool drains, and only a GREEN retry replaces
  # the verdict.
  if (@($fails | Where-Object { $_ -match 'FAIL group \S* ?exited non-zero' }).Count) { $script:initFailSig[$Name] = 'group-crash' }
  # A suite KILLED at its per-suite cap is not a verdict either. Measured 2026-12-17 in one land gate
  # beside ~620 processes: SEVEN suites hit `TIMEOUT after 25 min` at once (publish 1794 s, post-land hook
  # 1585 s, …) while the same suites pass alone in seconds to minutes - the cap was measuring the box. The
  # retry block below re-runs it ONCE, serially, with a larger cap; a genuinely wedged suite stays red.
  if ($TimedOut) { $script:initFailSig[$Name] = 'cap-killed' }
  # Under -Parallel > 1 this `sec` is WALL-CLOCK under contention, not this suite's cost: every suite
  # competes for the box, so the number is shared with the suites running beside it. Say it on the line
  # so nobody reads a pooled number as a per-suite cost again (2026-11-27: a pooled sec=47 printed on
  # three unrelated suites - identical, because it was the run total - was read as each suite's own 47 s
  # and a 30 s delay was attributed to the wrong code). Both suffixes are appended AFTER the fields scripts
  # and humans parse (`exit=`, `pass=`, `fail=`, `sec=`) so the format stays parseable; a solo run
  # (-Parallel 1) leaves $usePool false, so it only gains the t0/t1 window and drops this note.
  $costNote = if ($usePool) { " (pooled: wall-clock under contention; -Only '$Name' for its own cost)" } else { '' }
  # t0/t1 go AFTER every field scripts and humans parse, like the pool note: a window that stands alone in
  # the run is that suite's own cost even under -Parallel (see Start-Suite).
  $span = if ($T0 -and $T1) { " t0=$T0 t1=$T1" } else { '' }
  Write-Host ("{0,-15} exit={1} pass={2} fail={3} sec={4}{5}{6}" -f $Name, $Code, @($Lines | Where-Object { ("$_" -cmatch '^\s*PASS\b') -or ("$_" -match '^\s*ok\b') }).Count, $fails.Count, $Sec, $span, $costNote)
  $fails | ForEach-Object { Write-Host "   $_" }
  if ($TimedOut) { Write-Host "   TIMEOUT after $TimeoutMin min" }
  $failed = [bool]($Code -or $TimedOut)
  if ($failed -and -not $fails.Count -and $useProc) { @($Lines | Where-Object { "$_".Trim() }) | Select-Object -Last 15 | ForEach-Object { Write-Host "   | $_" } }
  if ($failed -and $useProc -and $LogDir -and $LogPath) { Write-Host "   log: $LogPath" }
  return $failed
}
function Read-LogLines([string]$Log) {
  if (-not (Test-Path -LiteralPath $Log)) { return @() }
  # shared read: a process the suite left behind may still hold the file open
  $fs = [IO.File]::Open($Log, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
  try { $text = [IO.StreamReader]::new($fs, [Console]::OutputEncoding).ReadToEnd() } finally { $fs.Dispose() }
  @($text -split "`r?`n")
}
$usePool = $Parallel -gt 1
$useProc = [bool]$LogDir -or $TimeoutMin -gt 0 -or $usePool
New-Item -ItemType Directory $stage | Out-Null
Copy-Item (Join-Path $bin '*') $stage
Copy-Item (Join-Path $PSScriptRoot 'test-agentq.ps1') $stage
Copy-Item (Join-Path $PSScriptRoot 'test-agentq-v3.ps1') $stage
$pwshExe = @(Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue)[0].Source
if (-not $pwshExe) { $pwshExe = (Get-Process -Id $PID).Path }
if ($useProc) {
  $logRoot = if ($LogDir) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogDir) } else { Join-Path $stage 'logs' }
  New-Item -ItemType Directory -Force $logRoot | Out-Null
}

# A suite must not depend on how busy this machine is. Admission by load (ADR 0009 stage 0) judges a real
# start-latency probe: on a saturated workstation a lease or a second build inside a suite waited up to
# admission.maxHoldMin and suites failed that pass on an idle machine. Off for every suite; the suites
# that test admission clear the variable and fake the probe (AGENTQ_PROBE_FAKE).
$prevNoAdmission = $env:AGENTQ_NO_ADMISSION
$env:AGENTQ_NO_ADMISSION = '1'

$bad = @(); $ran = 0; $skipped = 0; $initFailSig = @{}; $retried = 0
$total = [Diagnostics.Stopwatch]::StartNew()
# Hash BEFORE the suites: a run that is edited mid-flight must not record the tree it did not test
# (2026-11-20: a 35-min full run was edited while it ran; without this the record would have claimed
# "green" for code the suites never saw).
$hashAtStart = Get-SourceHash
# ADR 0019: a FULL green run is also a gate verdict for its content (ps/bin/agentq-gate-cache.ps1), so the
# land gates of the same content - pre-gate, a second round, the in-queue gate - become a lookup.
# Condition (b) (coordinator ba444d3f, 2026-12-25): only a FULL run records - every suite, or the repo's
# whole gate list (-RepoSuites, which is what `gate.ps1 -LocalOnly` runs when it cannot prove a narrowing).
# -Only, -Skip and AGENTQ_TEST_SKIP make a narrowed run, and a narrowed run never records. Fingerprinted
# HERE, before any suite runs, and re-checked at the end exactly like the green record.
$gateCache = $null
$gcFullRun = (-not $onlyNames.Count) -and (-not $skipWhy.Count)
$gcGateList = [bool]$RepoSuites -and (-not $skipWhy.Count)
if ($env:AGENTQ_GATE_NO_CACHE -eq '1') { }
elseif (-not ($gcFullRun -or $gcGateList)) { Write-Host 'gate cache: this run records no gate verdict - narrowed (-Only, -Skip or AGENTQ_TEST_SKIP); only a full run or the full gate list records' }
else {
  $gcModule = Join-Path $bin 'agentq-gate-cache.ps1'
  if (Test-Path -LiteralPath $gcModule) {
    try {
      . $gcModule
      $gcCfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $bin 'agentq-config.json' }
      $gcCfg = Get-Content -LiteralPath $gcCfgPath -Raw | ConvertFrom-Json -AsHashtable
      # the repo NAME (the leaf of the git common dir's parent), as -RepoSuites resolves it: a slot names its repo
      $gcTop = Split-Path -Parent $root
      $gcKey = ''
      $gcCommon = "$(& git -C $gcTop rev-parse --path-format=absolute --git-common-dir 2>$null)".Trim()
      if ($LASTEXITCODE -eq 0 -and $gcCommon -and (Test-Path -LiteralPath $gcCommon)) { $gcKey = Split-Path (Split-Path ($gcCommon -replace '/', '\') -Parent) -Leaf }
      $gcScope = if ($gcKey) { Get-AqGateCacheScope $gcCfg $gcKey } else { $null }
      if ($gcScope) {
        $gcFp = Get-AqGateFingerprint $gcTop $gcScope
        $gcSource = if ($gcFullRun) { 'run-all full' } else { 'run-all -RepoSuites (full gate list)' }
        if ($gcFp) { $gateCache = @{ key = $gcKey; top = $gcTop; scope = $gcScope; fp = $gcFp; ttl = (Get-AqGateCacheTtlHours $gcCfg); source = $gcSource } }
        else { Write-Host "gate cache: this run records no gate verdict - uncommitted or untracked changes in $(Format-AqGateExclude $gcScope)" }
      }
    } catch { Write-Host "gate cache: unavailable ($($_.Exception.Message))"; $gateCache = $null }
  }
}
# Suites that must own the machine: they install, reap terminals, interrupt a shell or rewrite git state.
# Under -Parallel they are a barrier - the pool drains, they run alone, the pool resumes.
# `agentq v3` joined 2026-12-01: it asserts QUEUE-ORDER and a "waiter holds nothing while the machine is
# busy" race with a 2 s settle, so under pool contention the waiter was granted before the check read it and
# the suite reported `higher priority waiter goes first heavy` + `waiter holds nothing while machine busy`
# red. VERIFIED: it is GREEN alone (`-Only 'agentq v3'` exit 0, pass=21) and was RED only when pooled
# (exit 1, pass=19 fail=2 in a `-Parallel 4` run) - a flaky gate blocks a land spuriously, which is worse
# than the ~2 min the barrier costs.
# `land precheck` joined 2026-12-01 for the same reason as `agentq v3`: its (c) cases drive the LAND-SHARE
# wait (a competing lease is created, the land must ENTER the wait and then be admitted), and under pool
# contention the probe sees the caller's OWN session as the only holder, so no share refusal happens and it
# reads `land: NO GATE ... -> landed` instead of the wait - 6 checks red. VERIFIED: `-Only 'land precheck'`
# exit 0 pass=37 alone, exit 1 pass=31 fail=6 pooled in the same run.
# `land flakes` joined 2026-12-01 as well: it drives `agentq land` against fixture repos whose land must
# FAIL and be retried/quarantined, but the machine-level admission/slot state is the REAL one, so under a
# 4-suite pool the fixture lands behaved differently and 13 checks read "NO GATE ... -> landed" instead of
# the quarantine path. VERIFIED: `-Only 'land flakes'` exit 0 pass=16 in 195 s; exit 1 pass=8 fail=13 pooled.
# `lease spawns` joined 2026-12-01 too: it leases scratch slots and asserts both the grant and the 180s
# bound; pooled, the other suites hold the scratch pool and its child sat at the bound (`AQ child exceeded
# the 180s bound and was KILLED`) - 2 checks red, 202s. VERIFIED: `-Only 'lease spawns'` exit 0 pass=15 in
# 8 s. A suite that competes for the SAME pool it measures cannot run beside suites that take from it.
# `git net timeout` joined 2026-12-01: it performs a REAL `git fetch` and asserts it finishes in under
# 30 s, so a loaded machine (the pool churning 4 suites) makes the control fetch exceed the bound and even
# trips the belt-and-braces `http.lowSpeedTime` it exists to verify - red for the runner, not the code.
# `land pregate` was REMOVED from serial-only on 2026-12-01 after it HUNG the gate (measured: the gate sat
# on `BARRIER land pregate` for over an hour, the suite's fixture never finishing). The suite isolates its
# own AGENTQ_HOME+CODAI_WT_ROOT (temp), so serialising it did not help; running it POOLED (its historical
# mode, where it was green) avoids the barrier hang. If it goes red under load it fails FAST instead of
# stalling the whole gate, which is the property a land gate needs.
# `land share lock` and `land holder reap` joined 2026-12-24 (ADR 0017): they measure a land's heartbeat, its bounded
# slot wait and a reaper's verdict on real processes in seconds, so a churning pool reads as a stalled holder.
# `jobs` joined 2026-12-25 for the same reason: it bounds wait-job in seconds on real child processes. Pooled, two runs
# went red on four of its timing checks (the cloud-placement 3 s window, the bound + startup check, and auto-bind plus
# the wake metric off one 2 s job), while it was 93/93 green alone (224 s). It is not in the land gate list, so this
# costs a full run ~4 serial minutes and a land nothing.
# `runbuild cloud aware` joined 2026-12-25: its h-section judges run-build's 3 s marker and 9 s hard window on real child
# processes that run BelowNormal. Pooled, on a box reading ~90 % CPU busy, release full runs #3 and #4 went red there
# (a burner and a resuming child were starved past those windows), while the section was green alone (98 s). Its
# verdicts are now causal (the children's own CPU trace and print times); serial cuts the pool's own share of that load.
$serialOnly = @('install', 'term interrupt', 'reap terminals', 'git-autosync', 'guard cloud', 'deploy guard', 'agentq v3', 'land precheck', 'lease spawns', 'land flakes', 'git net timeout', 'land share lock', 'land holder reap', 'jobs', 'runbuild cloud aware')
$running = @()
function Get-SuiteArgv($a) {
  # -Command text goes base64 (-EncodedCommand) so it needs no quoting on the cmd.exe line;
  # -OutputFormat Text because an encoded command otherwise writes errors as CLIXML into the log
  if ($a[0] -eq '-Command') { @('-NoProfile', '-OutputFormat', 'Text', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(($a[1..($a.Count - 1)] -join ' ')))) } else { @('-NoProfile') + $a }
}
function Get-SuiteLog([string]$k) { Join-Path $logRoot (($k -replace '[^A-Za-z0-9._-]+', '-') + '.log') }
# PER-SUITE CAP (2026-12-16). `-TimeoutMin` exists to bound a WEDGED suite, not a heavy one, and one suite
# legitimately runs OTHER gates: `land pregate` drives real pre-gate/land fixtures (its own cost when alone is
# ~300 s, measured green at 45/0). Under a 72-suite pooled gate it took 1802 s and the 25-min cap marked the
# WHOLE run red (measured in aq33: TOTAL sec=3718, failed=1, `FAILED: land pregate`, TIMEOUT after 25 min,
# pass=57 fail=0 - not one assertion had failed). A cap that kills a suite that is merely slow turns the box's
# load into a verdict about the topic, so this one gets double; everything else keeps the default.
function Get-SuiteTimeoutSec([string]$k) {
  # 3x, not 2x (2026-12-17): the doubled cap was still short. Measured alone on a saturated box (this
  # session's own 6 lands + 4 pools beside ~600 processes): sec=3640 against a 3000 s cap at -TimeoutMin
  # 25, reported as `exit=1 pass=47 fail=0` - killed, never judged, and a killed suite is marked FAILED,
  # which then reads as a red topic. The cost is the BOX (its own cost alone on a quiet machine is ~300 s),
  # so the cap has to be generous enough that only a genuine wedge hits it.
  if ($k -in 'land pregate', 'land pregate slots', 'land pregate quarantine') { return ([int]$TimeoutMin * 60) * 3 }
  return ([int]$TimeoutMin * 60)
}
# finish one pooled suite: wait (or kill on timeout), print, and answer whether it failed
function Finish-Suite($j) {
  $expired = $j.TimeoutSec -gt 0 -and $j.Sw.Elapsed.TotalSeconds -gt $j.TimeoutSec
  if ($expired -and -not $j.Proc.HasExited) {
    $j.TimedOut = $true; $j.TimeoutSec = 0
    Stop-Logged $j.Proc
    $null = $j.Proc.WaitForExit(15000)
  }
  $r = Complete-Suite $j
  $script:ran++
  [bool](Report-Suite $r.Name $r.Code $r.TimedOut $r.Sec @(Read-LogLines $r.Log) $r.Log $r.T0 $r.T1)
}
function Drain-Pool {
  # Finish in EXIT order, not start order (2026-12-20). Complete-Suite reads the stopwatch and stamps t1
  # when it is CALLED, and the old loop waited on the oldest suite first - so every suite that had already
  # exited was charged the oldest one's remaining time. Measured in one land gate: `status readonly` 285 s,
  # `journal ts` 268 s and `slot budget` 266 s, all with t1=18:55:24 (the second `land pregate` ended);
  # alone they take 29.5 s, 2.1 s and 65.1 s. `agentq timings` then ranked them as the slowest suites.
  while ($script:running.Count) {
    $j = $null
    foreach ($c in @($script:running)) {
      $expired = $c.TimeoutSec -gt 0 -and $c.Sw.Elapsed.TotalSeconds -gt $c.TimeoutSec
      if ($c.Proc.HasExited -or $expired) { $j = $c; break }
    }
    if (-not $j) { Start-Sleep -Milliseconds 200; continue }
    $script:running = @($script:running | Where-Object { $_ -ne $j })
    if (Finish-Suite $j) { $script:bad += $j.Name }
  }
}
# ADR 0019 D2 (2026-12-24): under -Parallel the ORDER is the schedule. A serial-only suite drained the WHOLE pool
# where it sat in the table - up to n-1 idle workers waiting for the slowest running suite, ~13 times in a full
# run - and a long suite that happened to start last set the finish time. Now the serial-only suites run FIRST
# (alone and one after another, in table order - exactly as before, only earlier), and the pool starts
# LONGEST-first by the durations the last pooled run recorded (unknown ones first: they may be long). Which
# suites run, their isolation, their verdicts and the BARRIER lines are unchanged; only WHEN each one starts
# moves. -Parallel 1 keeps the table order.
$script:SuiteSecs = @{}
$suiteSecFile = Join-Path $(if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }) 'suite-seconds.json'
# Merged into the file (other suites' durations stay), written atomically; a failed write only costs order.
function Save-SuiteSecs {
  try {
    $secMerged = @{}
    if (Test-Path -LiteralPath $suiteSecFile) {
      try { $secOld = Get-Content -LiteralPath $suiteSecFile -Raw | ConvertFrom-Json -AsHashtable; if ($secOld -is [Collections.IDictionary]) { foreach ($sk in $secOld.Keys) { $secMerged[$sk] = $secOld[$sk] } } } catch { }
    }
    foreach ($sk in $script:SuiteSecs.Keys) { $secMerged[$sk] = $script:SuiteSecs[$sk] }
    New-Item -ItemType Directory -Force (Split-Path -Parent $suiteSecFile) | Out-Null
    $secTmp = "$suiteSecFile.$PID.tmp"
    [IO.File]::WriteAllText($secTmp, ($secMerged | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $secTmp -Destination $suiteSecFile -Force
  } catch { }
}
if ($usePool) {
  $prevSecs = $null
  try { if (Test-Path -LiteralPath $suiteSecFile) { $prevSecs = Get-Content -LiteralPath $suiteSecFile -Raw | ConvertFrom-Json -AsHashtable } } catch { $prevSecs = $null }
  if (-not ($prevSecs -is [Collections.IDictionary])) { $prevSecs = @{} }
  $barrierFirst = @($selected | Where-Object { $serialOnly -contains $_ })
  $poolRest = @($selected | Where-Object { $serialOnly -notcontains $_ })
  $poolUnknown = @($poolRest | Where-Object { -not $prevSecs.Contains($_) })
  $poolKnown = @($poolRest | Where-Object { $prevSecs.Contains($_) } | Sort-Object { $(try { [double]$prevSecs[$_] } catch { 0.0 }) } -Descending)
  $selected = @($barrierFirst) + @($poolUnknown) + @($poolKnown)
}
foreach ($k in $selected) {
  $a = $suites[$k]
  if ($skipWhy.ContainsKey($k)) { Write-Host "SKIP $k ($($skipWhy[$k]))"; $skipped++; continue }
  if ($a[0] -eq '-File' -and -not (Test-Path $a[1])) { Write-Host "SKIP $k (missing $($a[1]))"; $skipped++; continue }
  if ($usePool -and -not ($serialOnly -contains $k)) {
    # a free slot, or the barrier of a serial-only suite (or the end of the list)
    while ($running.Count -ge $Parallel) {
      foreach ($j in @($running)) {
        $expired = $j.TimeoutSec -gt 0 -and $j.Sw.Elapsed.TotalSeconds -gt $j.TimeoutSec
        if ($j.Proc.HasExited -or $expired) {
          $running = @($running | Where-Object { $_ -ne $j })
          if (Finish-Suite $j) { $bad += $j.Name }
          break
        }
      }
      if ($running.Count -ge $Parallel) { Start-Sleep -Milliseconds 200 }
    }
    $log = Get-SuiteLog $k
    try { $running += Start-Suite $k (Get-SuiteArgv $a) $log }
    catch { $ran++; $bad += $k; Write-Host "$k exit=1"; Write-Host "   FAIL run-all could not start the suite: $($_.Exception.Message)" }
    continue
  }
  if ($running.Count) { Drain-Pool }
  # Under -Parallel > 1 this suite is a serial-only BARRIER: the pool has just drained and no other suite
  # starts until it finishes, so a long one is minutes of legitimate silence. State the fact on both sides,
  # so the silence reads as a barrier instead of a hang (2026-11-27: exactly that silence on the `install`
  # barrier was misread as a `-Parallel 8` hang). A solo run (-Parallel 1) sets $barrier false and is unchanged.
  $barrier = $usePool -and ($serialOnly -contains $k)
  if ($barrier) { Write-Host "BARRIER $k (serial-only: no suite starts until it finishes)" }
  $sw = [Diagnostics.Stopwatch]::StartNew(); $t0 = (Get-Date).ToString('HH:mm:ss'); $code = 0; $timedOut = $false; $log = $null
  if ($useProc) {
    $log = Get-SuiteLog $k
    try {
      $r = Invoke-Logged $pwshExe (Get-SuiteArgv $a) $log (Get-SuiteTimeoutSec $k)
      $code = $r.Code; $timedOut = $r.TimedOut; $out = @(Read-LogLines $log)
    } catch { $code = 1; $out = @("FAIL run-all could not start the suite: $($_.Exception.Message)") }
  } else {
    $out = @(& pwsh -NoProfile @a 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
  }
  $ran++
  if (Report-Suite $k $code $timedOut ([int][math]::Round($sw.Elapsed.TotalSeconds)) $out $log $t0 (Get-Date).ToString('HH:mm:ss')) { $bad += $k }
  if ($barrier) { Write-Host "BARRIER $k done (pool resumes)" }
}
if ($running.Count) { Drain-Pool }
  # RETRY (2026-12-16) - one bounded, serial re-run for suites whose PROCESS never initialised.
  # MEASURED in a real land gate (aq28): with the box at 48/48 task slots, 31 of 71 suites exited
  # -1073741502 (0xC0000142, STATUS_DLL_INIT_FAILED) at the SAME second, and the gate log carried
  # `The Win32 internal error "No process is on the other end of the pipe." 0xE9 occurred while setting the
  # console window title` - a resource storm, not a code failure. The run charged every one of those suites
  # to the topic, the gate went red with `failed=31`, and the land died with it. A suite that could not START
  # says nothing about what it tests, so each such suite is re-run ONCE, here, where the pool has drained and
  # nothing else competes; a green retry REPLACES the red. Only this exact signature retries: a suite that
  # really failed keeps its red, and a retry that fails again keeps it too (reported as `<name> (retry)`).
  $initFails = @($bad | Where-Object { $initFailSig.ContainsKey($_) } | Select-Object -Unique)
  foreach ($k in $initFails) {
    $a = $suites[$k]
    $log = Get-SuiteLog $k
    Write-Host "RETRY $k (infra signature: $($initFailSig[$k]); the pool is drained now - a crashed process/worker is not a verdict)"
    $sw = [Diagnostics.Stopwatch]::StartNew(); $t0 = (Get-Date).ToString('HH:mm:ss'); $code = 1; $timedOut = $false; $out = @()
    if ($useProc) {
      # A cap-killed suite gets 3x on the retry: re-running it under the same cap would merely kill it again
      # (the box is the variable, and the pool is drained by now, so 3x is a ceiling it cannot reach).
      $retryCap = if ("$($initFailSig[$k])" -eq 'cap-killed') { (Get-SuiteTimeoutSec $k) * 3 } else { Get-SuiteTimeoutSec $k }
      try { $r = Invoke-Logged $pwshExe (Get-SuiteArgv $a) $log $retryCap; $code = $r.Code; $timedOut = $r.TimedOut; $out = @(Read-LogLines $log) }
      catch { $code = 1; $out = @("FAIL run-all could not start the suite (retry): $($_.Exception.Message)") }
    } else {
      $out = @(& pwsh -NoProfile @a 2>&1 | ForEach-Object { "$_" }); $code = $LASTEXITCODE
    }
    $retried++
    $stillBad = Report-Suite "$k (retry)" $code $timedOut ([int][math]::Round($sw.Elapsed.TotalSeconds)) $out $log $t0 (Get-Date).ToString('HH:mm:ss')
    if (-not $stillBad) { $bad = @($bad | Where-Object { $_ -ne $k }); Write-Host "   recovered: $k started on the retry - the first verdict was the box, not the code" }
  }
  # Platform-aware: `cmd /c rmdir` is meaningless on Linux, where it also SPAMMED an error per run.
  Remove-Item -Recurse -Force -LiteralPath $stage -ErrorAction SilentlyContinue
if ($null -ne $prevNoAdmission) { $env:AGENTQ_NO_ADMISSION = $prevNoAdmission } else { Remove-Item Env:AGENTQ_NO_ADMISSION -ErrorAction SilentlyContinue }
Write-Host ("TOTAL sec={0} suites={1} failed={2} skipped={3}" -f [int][math]::Round($total.Elapsed.TotalSeconds), $ran, $bad.Count, $skipped)
if ($retried) {
  $recovered = @($initFails | Where-Object { $_ -notin $bad }).Count
  Write-Host "RETRIED $retried suite(s) hit an infra signature (process init / crashed worker) and were re-run serially: $recovered recovered (the box, not the code), $($retried - $recovered) still red"
}
if ($bad) { Write-Host "FAILED: $($bad -join ', ')"; exit 1 }
# -Only/-Skip (or missing files) can leave nothing to run: that is not a pass
if (-not $ran) { Write-Host 'NO SUITES RAN'; exit 1 }
# A FULL green run (no -Only/-Skip, nothing skipped) is the record `install.ps1` trusts for an unchanged
# tree, so a repeat install does not pay the whole suite again.
if (-not $onlyNames.Count -and -not $skipWhy.Count -and -not $skipped) {
  try {
    New-Item -ItemType Directory -Force (Split-Path $greenFile) | Out-Null
    $hashNow = Get-SourceHash
    if ($hashNow -ne $hashAtStart) { Write-Host 'green record: NOT written - ps/ changed while the suites ran (this green is for neither tree)' }
    else {
    [ordered]@{ hash = $hashNow; at = (Get-Date).ToString('s'); suites = $ran
      sec = [int][math]::Round($total.Elapsed.TotalSeconds); psver = "$($PSVersionTable.PSVersion)"; machine = [Environment]::MachineName } |
      ConvertTo-Json -Compress | Set-Content -LiteralPath $greenFile -Encoding utf8
    Write-Host "green record: $greenFile"
    }
  } catch { Write-Host "green record: not written ($($_.Exception.Message))" }
}
# The gate-cache record (condition b): every selected suite ran (nothing skipped, not even a missing file)
# and passed - a red run exited above - on the content fingerprinted before the first suite started.
if ($gateCache) {
  if ($skipped) { Write-Host "gate cache: NOT recorded - $skipped suite(s) were skipped, so this is not a full run" }
  else {
    try {
      $gcNow = Get-AqGateFingerprint $gateCache.top $gateCache.scope
      if (-not $gcNow -or $gcNow.key -ne $gateCache.fp.key) { Write-Host 'gate cache: NOT recorded - the content changed while the suites ran' }
      elseif (Write-AqGateGreen $gateCache.key $gateCache.fp @($selected) $gateCache.source ([int][math]::Round($total.Elapsed.TotalSeconds)) $gateCache.ttl) {
        Write-Host "gate cache: recorded and journaled - this content passed all $ran suites ($(Format-AqGateFingerprint $gateCache.fp)); a land gate of it is a lookup"
      } else { Write-Host 'gate cache: NOT recorded - the journal could not take the gate-cache-record line (a record must be on the journal)' }
    } catch { Write-Host "gate cache: not recorded ($($_.Exception.Message))" }
  }
}
Write-Host 'ALL SUITES PASS'; exit 0
