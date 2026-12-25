<#
.SYNOPSIS
  agentq's land gate (`run-all.ps1 -RepoSuites`, 26 suites) submitted to the devcloud pool.

.DESCRIPTION
  agentq calls this as `landGate.agentq`. The gate ran on this workstation and was MEASURED at
  2160 s (36 min) of CPU for 26 suites - `TOTAL sec=2160 suites=26 failed=0`, 2026-11-25 - the last
  big local consumer in the land flow. This wrapper submits the same suite list to the dedicated
  Windows workspace `ws-agentq` (a lane proven to run `pwsh -NoProfile -File <script>`, the
  caelia / vitals-win shape) and returns the pool's exit code, so a land stops competing with the
  editor for this machine.

  ONE THING THE POOL CANNOT DERIVE, resolved HERE and passed along. `run-all.ps1` reads
  `gateSuites.<repo>`, where `<repo>` is the leaf of the parent of the git COMMON dir. agentq ships
  the pool a bundle of commits plus a patch of the working tree, and the runner builds the checkout
  with `git init` + `git fetch <bundle> HEAD:refs/devcloud/in/<job>` + `git checkout --detach <sha>`:
  that checkout has no `origin` remote and no tags, and its git common dir is `<checkout>/.git`, so
  the derived name is the CHECKOUT DIRECTORY's name - not `agentq`. A gate that derived it there
  would exit 2 with `run-all: -RepoSuites: no gateSuites.<name>`. So the repo key is named
  EXPLICITLY: this wrapper resolves the list under the key `agentq` and REFUSES to submit (exit 1)
  when the config cannot answer, and the remote half
  (`ps/devcloud/pool-suites.ps1 -RepoKey agentq`) repeats the resolution on the checkout and fails
  LOUDLY (non-zero) if the key is missing. A gate must never fail open on a pool checkout - the
  marcai precedent is exactly that hazard: `land-loss.mjs` prints "origin/main is not a ref here
  (shallow clone?) - nothing to check" and returns 0.

  The submission is made on the `verify` resource, NOT `build`: the land gate already runs THROUGH
  `run-build` (`agentq-v2.ps1` `Invoke-GateRun` -> `run-build.ps1`, which queues on `build:<repo>`,
  cap 1), so a nested submission on that same resource would wait for a ticket its own parent holds
  and the land would deadlock until the timeout. `verify` has the same cap, so the pool work is
  still serialised - the land just cannot deadlock against itself. Same choice as caelia, brivio
  and marcai.

  The exit code is the remote one (0 = pass), parsed from agentq's `[devcloud] exit <n>` trailer, so
  agentq reads this gate exactly like a local command. No trailer at all is exit 3, never 0.

  Examples:
    pwsh -NoProfile -File ps/devcloud/gate.ps1               # land gate on the pool (what agentq calls)
    pwsh -NoProfile -File ps/devcloud/gate.ps1 -DryRun       # print the plan, submit nothing
    pwsh -NoProfile -File ps/devcloud/gate.ps1 -LocalOnly    # today's local command, verbatim
    pwsh -NoProfile -File ps/devcloud/gate.ps1 -Help

.PARAMETER Resource
  agentq resource the submission queues on. Default `verify` - never `build` here (see above).

.PARAMETER Workspace
  agentq cloud workspace name. Default `agentq` (`cloudWorkspaces.agentq` -> `cloudRegistry.agentq`).

.PARAMETER TimeoutMin
  Wall-clock cap given to agentq. Default 90. The first run on a cold workspace also warms its
  checkouts and its pnpm store. Raised 60 -> 90 on 2026-11-27: `gateSuites.agentq` grew to 42 suites
  and a live run was killed at `[devcloud] timeout after 3600s` with 30/42 done (measured effective
  concurrency ~0.8 at -Parallel 4 - the suites are contention-bound on one pool checkout), so 3600 s
  was structurally below the ~4200-4600 s the full list needs. A gate that cannot finish inside its
  own cap is a land that can never pass.

.PARAMETER PoolParallel
  Suite concurrency inside the pool job. Default 4, the value every measurement so far was taken at.
  Raising it barely moves the total: the effective concurrency measured ~0.8 at 4 and the suites are
  contention-bound on ONE pool checkout (git/lease work shares the same tree), so 4 -> 8 bought 1.3%
  (1035.7 s vs 1049.2 s, i.e. inside the noise - a `-Parallel 8` "hang" was a misread of the serial
  `install` barrier's legitimate silence). Exposed so a future change is measurable, not assumed.

.PARAMETER SuiteTimeoutMin
  Kill a single suite (whole process tree) after n minutes and count it as failed. Default 25, applied on
  the `-LocalOnly` half only - the pool half has passed `-TimeoutMin 20` since 2026-11-27 for the same
  reason. It exists so a WEDGED suite cannot hold `land:<repo>` (cap 1) forever and stall the repo's whole
  land queue; the failure is reported WITH the suite's log, so the bound never hides what went wrong.

.PARAMETER Repo
  Repository to bundle. Default: this script's own repo (resolved through git, so a leased worktree
  slot resolves to the repo agentq knows about).

.PARAMETER Purpose
  Recorded on the agentq ticket. Defaults to a description of the gate.

.PARAMETER LocalOnly
  Run TODAY's local command verbatim - `run-all.ps1 -RepoSuites -Parallel 4` - instead of submitting
  to the pool. It prints exactly which command it ran.

  It was an escape hatch for a pool outage. Since 2026-12-01 it is ALSO the DESIGNED mode for THIS
  repo: `landGate.agentq` in ps/bin/agentq-config.json carries `-LocalOnly`. The agentq suites test
  the machine they run on - they spawn `pwsh -File` against the checkout, create real git worktrees,
  read the ledger engine at `E:\gh\standard` and inspect the INSTALLED copy under `~\.copilot` - and
  the pool VM is a different box, so 6 suites failed there for reasons of the BOX, not the branch
  (measured 2026-12-01, ws-agentq: `prewarm verb` fake-gcloud never invoked, `tracker lint`/`tracker
  schema` "ledger engine was not found", `install` saw another installed copy). Every one of them
  passes locally, so on the pool the gate was a false red that blocked the land. It is still NOT a way
  to make a NORMAL land pass: the local run executes the same suite list and the same exit-code rule.

.PARAMETER DryRun
  Print the exact `agentq run` invocation and exit 0 without queueing anything.

.PARAMETER AllowLocalFallback
  Let agentq run the gate locally when `ws-agentq` is unavailable, instead of failing fast. Use only
  to diagnose a workspace outage.

.PARAMETER Help
  Print this help and exit 0.
#>
[CmdletBinding()]
param(
    [string]$Resource = 'verify',
    [string]$Workspace = 'agentq',
    [int]$TimeoutMin = 90,
    [int]$PoolParallel = 4,
    [int]$SuiteTimeoutMin = 25,
    [string]$Repo,
    [string]$Purpose,
    [switch]$LocalOnly,
    [switch]$DryRun,
    [switch]$AllowLocalFallback,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

# The repo key this gate resolves its suite list under. Named, never derived: the pool checkout is not
# called `agentq` and run-all's default derivation would refuse there (see the note above).
$RepoKey = 'agentq'

if ($Help) {
    @'
ps/devcloud/gate.ps1 - agentq's land gate on the devcloud pool (landGate.agentq)

  pwsh -NoProfile -File ps/devcloud/gate.ps1                 submit gateSuites.agentq to ws-agentq
  pwsh -NoProfile -File ps/devcloud/gate.ps1 -DryRun         print the plan, submit nothing
  pwsh -NoProfile -File ps/devcloud/gate.ps1 -LocalOnly      run today's local command, verbatim
  pwsh -NoProfile -File ps/devcloud/gate.ps1 -Resource verify -Workspace agentq -TimeoutMin 90

  -LocalOnly  runs `run-all.ps1 -RepoSuites -Parallel 4` HERE, on this workstation, and submits
              nothing. For a pool outage only - it is never a way to make a land pass.
  -DryRun     prints the `agentq run` argv, the resolved suite count and the remote command, then
              exits 0 without queueing anything.

  Exit code is the pool's exit code, parsed from `[devcloud] exit <n>`; a missing trailer exits 3.
'@
    exit 0
}

# A native command's stderr is not a reason to abort: git writes warnings there (CRLF hints) and this
# script only reads its stdout. PowerShell 7.4+ turns stderr into a terminating error under `Stop`,
# which would kill the gate before it is submitted.
if (Test-Path variable:PSNativeCommandUseErrorActionPreference) { $PSNativeCommandUseErrorActionPreference = $false }

# Never silently fall back to this workstation: `-Where cloud` alone degrades to a local run when the
# workspace is unavailable (agentq-cloud exit 4), which is the very thing this gate avoids.
if (-not $AllowLocalFallback) { $env:AGENTQ_CLOUD_STRICT = '1' }

# ps/devcloud/gate.ps1 -> the repo root is two levels up. A leased slot IS a checkout, so this resolves
# the same tree agentq will bundle.
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if (-not $Repo) { $Repo = $repoRoot }

# --- (i) the precondition that depends on this checkout, resolved LOCALLY --------------------------
# No git ref is needed here (unlike brivio's `--base` or marcai's `origin/main`): what the pool would
# derive WRONGLY is the suite-list key. Resolve it explicitly and refuse to submit when the config
# cannot answer - a gate that submits with no suites is not a gate.
$cfgPath = Join-Path $repoRoot 'ps\bin\agentq-config.json'
$gateList = @()
if (-not (Test-Path -LiteralPath $cfgPath)) {
    "AGENTQ-CLOUD-GATE: no config at $cfgPath - refusing to submit a gate whose suite list cannot be resolved."
    exit 1
}
try {
    $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json -AsHashtable
} catch {
    "AGENTQ-CLOUD-GATE: cannot parse $cfgPath ('$($_.Exception.Message)') - refusing to submit a gate whose suite list cannot be resolved."
    exit 1
}
$gs = if ($cfg -is [Collections.IDictionary] -and $cfg.ContainsKey('gateSuites')) { $cfg['gateSuites'] } else { $null }
if ($gs -is [Collections.IDictionary] -and $gs.ContainsKey($RepoKey)) {
    $gateList = @($gs[$RepoKey] | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
}
if (-not $gateList.Count) {
    "AGENTQ-CLOUD-GATE: no gateSuites.$RepoKey in $cfgPath - refusing to submit a gate the pool would run with NO suites."
    exit 1
}

# --- (i-a) the gate cache (ADR 0019): this exact content already passed these suites -> PASS, run nothing.
# Checked BEFORE any lane is probed or woken: a verdict already on record needs no machine at all. A land
# runs THIS script for its pre-gate, again when origin/main moved during it, and once more for the in-queue
# gate in the land slot - nearly always on the SAME content, because main mostly moves only in the tracker
# mirror (.agentq/**, excluded). 2026-12-24: one land paid 52 + 42 + 50 min for one verdict.
# The three conditions it runs under (coordinator ba444d3f, 2026-12-25):
#   (a) the key is the WHOLE repo at HEAD minus gateCacheExclude.<repo>; a dirty or untracked path anywhere
#       else means no key, so this content is gated for real;
#   (b) only a FULL green run records (run-all.ps1: every suite, or the whole gate list with nothing
#       skipped) - this script NEVER records, so a narrowed pass never enters the cache;
#   (c) every hit it passes on is a journal line, written BEFORE the pass; a hit that cannot be journaled
#       is not used. -DryRun reports what the cache would do and journals nothing.
# A repo with no gateCacheExclude entry, a dirty tree or AGENTQ_GATE_NO_CACHE=1 runs exactly as before.
$gateFp = $null; $gateScope = $null; $gateCacheTtl = 24.0
$gateCacheModule = Join-Path $repoRoot 'ps\bin\agentq-gate-cache.ps1'
if ($env:AGENTQ_GATE_NO_CACHE -eq '1') { "AGENTQ-CLOUD-GATE: gate cache off (AGENTQ_GATE_NO_CACHE=1) - running." }
elseif (Test-Path -LiteralPath $gateCacheModule) {
    try {
        . $gateCacheModule
        $gateScope = Get-AqGateCacheScope $cfg $RepoKey
        if ($gateScope) {
            $gateCacheTtl = Get-AqGateCacheTtlHours $cfg
            $gateFp = Get-AqGateFingerprint $repoRoot $gateScope
            if (-not $gateFp) {
                "AGENTQ-CLOUD-GATE: gate cache not used - uncommitted or untracked changes in $(Format-AqGateExclude $gateScope) (the files on disk are not the committed content)."
            } else {
                $hit = Find-AqGateGreen $RepoKey $gateFp $gateList $gateCacheTtl
                if ($hit) {
                    $hitHead = "$($hit['head'])"
                    $hitWhat = "this content ($(Format-AqGateFingerprint $gateFp)) already passed all $($gateList.Count) suites at $($hit['at']) ($(@($hit['sources']) -join '; '), HEAD $($hitHead.Substring(0, [Math]::Min(10, $hitHead.Length))))"
                    if ($DryRun) {
                        "AGENTQ-CLOUD-GATE: -DryRun - the gate cache WOULD pass this gate: $hitWhat. Nothing run, nothing journaled."
                        exit 0
                    }
                    $journaled = Write-AqGateCacheEvent @{ event = 'gate-cache-hit'; resource = "gate-cache:$RepoKey"; repo = $RepoKey; key = $gateFp.key; head = $gateFp.head; suites = $gateList.Count; recordAt = "$($hit['at'])"; recordHead = $hitHead; recordSources = @($hit['sources']) }
                    if ($journaled) {
                        "AGENTQ-CLOUD-GATE: PASS from the gate cache - $hitWhat; nothing re-run (journaled: gate-cache-hit). AGENTQ_GATE_NO_CACHE=1 forces a run."
                        exit 0
                    }
                    "AGENTQ-CLOUD-GATE: gate cache: a green record matches, but the hit could not be journaled - not used (every hit must be on the journal); running."
                } else {
                    "AGENTQ-CLOUD-GATE: gate cache: no green record for this content ($(Format-AqGateFingerprint $gateFp)) - running."
                }
            }
        }
    } catch {
        "AGENTQ-CLOUD-GATE: gate cache unavailable ('$($_.Exception.Message)') - running."
        $gateFp = $null
    }
}

# --- (i-b) a lane that cannot RUN is not a lane ---------------------------------------------------
# `-Workspace` defaults to a HARD-CODED 'agentq' and is passed on as `-Ws`, so this gate never consulted
# `cloudWorkspaces`: a dead ws-agentq failed EVERY agentq land (measured 2026-12-15), i.e. the single
# machine that gates this repo was a single point of failure while healthy lanes sat idle. Two checks,
# cheapest first:
#   1. the `cloud-down` breaker (a LOCAL file): skip a candidate it has parked;
#   2. the runner HEARTBEAT (`ws/<ws>/heartbeat` in the job bucket): a workspace can be RUNNING with a
#      DEAD runner. ws-agentq's heartbeat froze at the second a job was claimed, survived a reset AND a
#      full stop/start, and its ssh timed out - yet a submit to it still succeeds, nothing ever claims the
#      job, and the land dies on an abort that reads exactly like a mid-run wedge.
# A lane is live when its heartbeat is younger than $LaneHeartbeatMaxSec. If NONE is live, run the SAME
# suite list on THIS host through the -LocalOnly path: the same gate, on the machine the gate was
# originally moved off, chosen only because there is nowhere else to run it. A land that never completes is
# worse than a gate that runs on the workstation. Self-healing: a live lane resumes the pooled path with no
# further change. An explicitly named -Workspace is honoured unless it has no live runner either.
$LaneHeartbeatMaxSec = 240
# An IDLE workspace self-suspends (the runner suspends the VM after IdleMin), so by the time a land
# arrives its heartbeat is stale by design - it is not dead, it is asleep. Rejecting it and falling back
# to the workstation is what made every agentq land a 36-91 min local run (measured 2026-12-15: the gate
# sat at 5458 s on this box while ws-agentq-lx was SUSPENDED and could have woken in ~60 s). So a stale
# candidate is WOKEN first (`agentq-cloud -Prewake` is a no-op on a RUNNING VM and resumes a suspended
# one) and only a lane that fails to reach RUNNING is skipped.
$LaneWakeWaitSec = 300
$JobBucket = 'dragos-devcloud-devcloud-jobs'
# A repo whose OWN gate command is `-LocalOnly` must not probe or wake a lane at all (2026-12-16). The
# probe is a `gcloud storage cat` per candidate plus, for a stale one, a Prewake that is bounded by
# $LaneWakeWaitSec - measured ~60 s on 2026-12-16 on a land whose `landGate.agentq` ALREADY carries
# `-LocalOnly`, so every second of it was spent deciding something the config had already decided (the
# log showed "ws-agentq-lx is RUNNING - submitting the gate there" and then "-LocalOnly ... nothing is
# submitted to the pool"). Read from the SAME config the land reads the command from, so no caller can
# forget it, and say so on stdout: a silent skip and a broken probe look identical otherwise.
$cfgGate = ''
if ($cfg -is [Collections.IDictionary]) {
  foreach ($k in 'landGate', 'gate') {
    if ($cfg.ContainsKey($k) -and $cfg[$k] -is [Collections.IDictionary] -and $cfg[$k].ContainsKey($RepoKey) -and $cfg[$k][$RepoKey]) { $cfgGate = "$($cfg[$k][$RepoKey])"; break }
  }
}
if (-not $LocalOnly -and $cfgGate -match '(^|\s)-LocalOnly(\s|$)') {
  $LocalOnly = $true
  "AGENTQ-CLOUD-GATE: $RepoKey's configured gate is -LocalOnly ($cfgGate) - no lane is probed or woken."
}
$cands = @()
if ($PSBoundParameters.ContainsKey('Workspace') -and $Workspace) { $cands = @($Workspace) }
else {
  $cw = if ($cfg -is [Collections.IDictionary] -and $cfg.ContainsKey('cloudWorkspaces')) { $cfg['cloudWorkspaces'] } else { $null }
  if ($cw -is [Collections.IDictionary] -and $cw.ContainsKey($RepoKey)) { $cands = @($cw[$RepoKey] | Where-Object { $_ }) }
}
if (-not $cands.Count) { $cands = @($Workspace) }
$downDir = Join-Path (Join-Path $env:USERPROFILE '.codai\coord') 'cloud-down'
$live = @()
$asleep = @()
# -LocalOnly (the DESIGNED mode for THIS repo - see the .PARAMETER note): the lane choice is irrelevant,
# so do NOT probe heartbeats and do NOT wake a VM for a gate that will never be submitted. Measured
# 2026-12-15: the land woke ws-agentq-lx (~60 s) and then printed `-LocalOnly` anyway.
foreach ($w in $(if ($LocalOnly) { @() } else { $cands })) {
  $parked = $false
  $f = Join-Path $downDir "$w.json"
  if (Test-Path -LiteralPath $f) {
    try {
      $d = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
      $u = if ($d.until -is [datetime]) { $d.until } else { [DateTime]::Parse("$($d.until)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) }
      $parked = ($u.ToUniversalTime() -gt [DateTime]::UtcNow)   # expired = usable again
    } catch { $parked = $false }                                   # unreadable = do not block
  }
  $age = [int]::MaxValue
  if (-not $parked) {
    try {
      $hb = (& gcloud storage cat "gs://$JobBucket/ws/$w/heartbeat" 2>$null | Out-String).Trim()
      if ($hb -match '"at":"([^"]+)"') {
        $a = [datetime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        $age = [int]([datetime]::UtcNow - $a).TotalSeconds
      }
    } catch { }
  }
  if ($age -lt $LaneHeartbeatMaxSec) { $live += $w; continue }
  if (-not $parked) { $asleep += $w }
  "AGENTQ-CLOUD-GATE: ws-$w cannot run this gate yet ($(if ($parked) { 'parked by the cloud-down breaker' } else { "no live runner: last heartbeat $([math]::Round($age / 60.0, 1)) min ago - waking it" }))."
}
# No live lane, but a wakeable (unparked, stale-heartbeat) one: WAKE it rather than run 90 min locally.
if (-not $LocalOnly -and -not $live.Count) {
  $cloud = Join-Path $PSScriptRoot '..\bin\agentq-cloud.ps1'
  foreach ($w in $asleep) {
    "AGENTQ-CLOUD-GATE: prewaking ws-$w (bounded $LaneWakeWaitSec s) - an idle workspace suspends itself by design."
    & pwsh -NoProfile -File $cloud -Ws $w -Prewake -PrewakeWaitSec $LaneWakeWaitSec *> $null
    if ($LASTEXITCODE -eq 0) { $live += $w; "AGENTQ-CLOUD-GATE: ws-$w is RUNNING - submitting the gate there."; break }
    "AGENTQ-CLOUD-GATE: ws-$w did not reach RUNNING (agentq-cloud exit $LASTEXITCODE) - trying the next candidate."
  }
}
if ($live.Count) {
  if ($live[0] -ne $Workspace) { "AGENTQ-CLOUD-GATE: using ws-$($live[0]) instead ($($cands -join ' -> '))." }
  $Workspace = $live[0]
} else {
  if ($LocalOnly) { "AGENTQ-CLOUD-GATE: -LocalOnly was asked for - no lane is probed or woken; running today's local command on $env:COMPUTERNAME." }
  else { "AGENTQ-CLOUD-GATE: NO candidate lane has a live runner ($($cands -join ', ')) - running this gate on $env:COMPUTERNAME instead of submitting a job no runner would claim." }
  $LocalOnly = $true
}

# --- the suite SELECTION: which of the $gateList suites did THIS change actually touch? -------------
# Computed HERE, where the git range (origin/main...HEAD) exists - a pool checkout has no origin refs,
# so it can only be TOLD the result. Every uncertainty falls back to the FULL list (see
# ps/bin/agentq-suite-inputs.ps1: fail-open toward running). `Proved` is false unless at least one suite
# still runs AND at least one skips AND no HARNESS global input changed, so a narrowing can never leave
# the gate with nothing to run. The widening rule, applied in the module and kept EXPLICIT there:
#   * HARNESS global (the runner, the suite table, the pool half, the module, THIS caller) - a change
#     alters which suites exist / how every suite runs / how this decision is made, so it widens to
#     EVERY suite and the message NAMES the changed file and the count (it is the evidence).
#   * SCOPED global (`ps/install.ps1`: an installer that runs no suite) - a change narrows to the suites
#     that DECLARE it (install / script scope / install wiring), never to all 43.
$selection = $null
try {
    . (Join-Path $repoRoot 'ps\bin\agentq-suite-inputs.ps1')
# Dot-sourcing does NOT scope the sourced script's parameters: ITS `param()` block assigns
# $RunPool / $Skip / $SuiteRepoKey / $PoolParallel straight INTO THIS SCOPE. Only PoolParallel collides
# here, and the effect is completely silent - `-PoolParallel 7` is accepted and then reads back as the
# sourced default 4, with no assignment anywhere in this file to grep for (2026-11-27; found by printing
# the variable: 7 at the top of the script, 4 thirty lines later). Re-assert from the BINDING.
if ($PSBoundParameters.ContainsKey('PoolParallel')) { $PoolParallel = [int]$PSBoundParameters['PoolParallel'] }
  # ...and only then may the repo's own poolParallel apply: assigned ABOVE the dot-source it would be
  # clobbered to the sourced default exactly like an explicit -PoolParallel was. An explicit binding
  # still wins, so the knob is (1) argv, (2) agentq-config.json, (3) the param default 4.
  if (-not $PSBoundParameters.ContainsKey('PoolParallel') -and $cfg -is [Collections.IDictionary] -and $cfg.ContainsKey('poolParallel') -and "$($cfg['poolParallel'])" -match '^\d+$') { $PoolParallel = [int]$cfg['poolParallel'] }
    $base = ''
    $u = "$(& git -C $repoRoot rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null)".Trim()
    if ($LASTEXITCODE -eq 0 -and $u) { $base = $u }
    elseif (& git -C $repoRoot rev-parse --verify --quiet origin/main 2>$null) { $base = 'origin/main' }
    if ($base) {
        $mb = "$(& git -C $repoRoot merge-base $base HEAD 2>$null)".Trim()
        if ($LASTEXITCODE -eq 0 -and $mb) { $base = $mb }
    }
    $selection = Select-AqSuites -Suites $gateList -Base $base -Head 'HEAD' -RepoRoot $repoRoot
} catch {
    "AGENTQ-CLOUD-GATE: suite selection failed ('$($_.Exception.Message)') - running the full list."
    $selection = $null
}
$narrow = [bool]($selection -and $selection.Proved)
$selectionReason = if ($selection) { "$($selection.Reason)" } else { 'selection unavailable (running the full list)' }

if (-not $Purpose) { $Purpose = "devcloud pool land gate (gateSuites.$RepoKey - $($gateList.Count) suites)" }

# --- -LocalOnly: today's command, verbatim (escape hatch, never a land shortcut) --------------------
if ($LocalOnly) {
    $runAll = Join-Path $repoRoot 'ps\tests\run-all.ps1'
  # -DryRun MUST be honoured on this path too (2026-12-16). The dry-run exit sits at the END of the
  # script, in the pool-argv block, so on the -LocalOnly path it was unreachable and a caller asking for
  # "print the plan, submit nothing" had the WHOLE gate started instead - measured: `gate.ps1 -DryRun`
  # printed the argv and then began running 28 suites on this workstation. A probe that costs 40 minutes
  # is worse than no probe: it is what an agent uses to answer "what would this gate do, cheaply".
  if ($DryRun) {
    "AGENTQ-CLOUD-GATE: -DryRun - printing the plan only; no suite is started."
    "  repo key:  $RepoKey ($($gateList.Count) suites)"
    "  selection: $selectionReason"
    "  local:     pwsh -NoProfile -File $runAll -RepoSuites -Parallel $PoolParallel -TimeoutMin $SuiteTimeoutMin"
    '  (dry run: nothing run)'
    exit 0
  }
    "AGENTQ-CLOUD-GATE: -LocalOnly - running TODAY's local command on this workstation; nothing is submitted to the pool."
  # -TimeoutMin: the pool half has bounded every suite since 2026-11-27 (`pool-suites.ps1` passes
  # `-TimeoutMin 20`) precisely so a wedged suite cannot hold a slot "until the infrastructure timeout";
  # the LOCAL half had no bound at all, and this is the half that gates agentq (`landGate.agentq`
  # carries -LocalOnly). A suite that wedges here therefore held `land:<repo>` (cap 1) FOREVER and every
  # sibling land of the repo queued behind it - `run-all.ps1`'s own header records `land pregate` doing
  # exactly that ("the gate sat on BARRIER land pregate for over an hour, the suite's fixture never
  # finishing"). 25 min is generous on THIS box: the slowest honest suite measured 2026-12-15 under a
  # 185-process load was `post-land hook` 332 s, then `agentq v2` 306 s and `guard forms` 272 s, so 25
  # min is ~4.5x the worst honest case and only fires on a real wedge. A suite that hits it is reported
  # as failed WITH its log, so the bound is a report, never a silent hold.
  "AGENTQ-CLOUD-GATE: & pwsh -NoProfile -File $runAll -RepoSuites -Parallel $PoolParallel -TimeoutMin $SuiteTimeoutMin"
    # run-all.ps1 reads AGENTQ_TEST_SKIP (its documented -Skip override), so the same narrowing applies here.
    if ($narrow) { $env:AGENTQ_TEST_SKIP = ($selection.Skip -join ',') } else { Remove-Item Env:AGENTQ_TEST_SKIP -ErrorAction SilentlyContinue }
    if ($narrow) { "AGENTQ-CLOUD-GATE: $selectionReason (AGENTQ_TEST_SKIP=$env:AGENTQ_TEST_SKIP)" } else { "AGENTQ-CLOUD-GATE: full list - $selectionReason" }
  & pwsh -NoProfile -File $runAll -RepoSuites -Parallel $PoolParallel -TimeoutMin $SuiteTimeoutMin
    $localCode = $LASTEXITCODE
    if ($localCode -eq 0) {
        "AGENTQ-CLOUD-GATE: PASS (local exit 0; the pool was not used)"
        # (b): the record, if any, was written by run-all itself - only for the FULL gate list.
        if ($gateFp -and $narrow) { "AGENTQ-CLOUD-GATE: gate cache: not recorded - a narrowed pass is never a cache verdict (only a full run or the full gate list records)." }
    }
    else { "AGENTQ-CLOUD-GATE: FAILED (local exit $localCode; the pool was not used)" }
    exit $localCode
}

# --- (ii) the remote command: separate argv tokens, each a word (the caelia / vitals-win shape) ----
# The lane runs `pwsh -NoProfile -File <script>`; the script resolves gateSuites.<RepoKey> on the
# CHECKOUT under test (not this tree) and fails loudly when the key is missing.
# A PROVEN narrowing travels in argv (a devcloud job carries NO environment): ps/bin/agentq-suite-inputs.ps1
# exports AGENTQ_TEST_SKIP and then runs the SAME pool half, so the suite list is still resolved on the
# checkout and a missing key still fails loudly there. With no proven narrowing the command is
# byte-for-byte today's, so the fallback path carries no new risk.
if ($narrow) {
    $inner = @('pwsh', '-NoProfile', '-File', 'ps/bin/agentq-suite-inputs.ps1', '-RunPool', '-SuiteRepoKey', $RepoKey, '-PoolParallel', "$PoolParallel", '-Skip', ($selection.Skip -join ','))
} else {
    $inner = @('pwsh', '-NoProfile', '-File', 'ps/devcloud/pool-suites.ps1', '-RepoKey', $RepoKey, '-Parallel', "$PoolParallel")
}

$agentq = Join-Path $HOME '.copilot/bin/agentq.ps1'
$argv = @(
    '-NoProfile', '-File', $agentq,
    'run', '-Resource', $Resource, '-Where', 'cloud', '-Ws', $Workspace,
    '-Repo', $Repo, '-Purpose', $Purpose, '-TimeoutMin', "$TimeoutMin",
    '--'
) + $inner

if ($DryRun) {

    'agentq ' + ($argv[3..($argv.Count - 1)] -join ' ')
    "  workspace: $Workspace   resource: $Resource"
    "  repo key:  $RepoKey ($($gateList.Count) suites: $($gateList -join ', '))"
    "  selection: $selectionReason"
    "  remote:    $($inner -join ' ')"
    "  repo:      $Repo"
    '  (dry run: nothing queued)'
    exit 0
}

$logDir = Join-Path $repoRoot '.copilot-tmp/agentq-cloud-gate'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir ("{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
"=== land gate on the pool: gateSuites.$RepoKey ($($gateList.Count) resolved; $selectionReason) on ws-$Workspace"
"=== log: $log"

& pwsh @argv 2>&1 | Tee-Object -FilePath $log
$agentqExit = $LASTEXITCODE

# Parse the trailer rather than trusting $LASTEXITCODE: agentq exits 3 for "someone else holds the
# resource", which is a queueing problem, not a gate result.
$remote = $null
$m = Select-String -Path $log -Pattern '\[devcloud\] exit (\d+)' | Select-Object -Last 1
if ($m) { $remote = [int]$m.Matches[0].Groups[1].Value }

if ($null -eq $remote) {
    "AGENTQ-CLOUD-GATE: no '[devcloud] exit' line in the log - agentq did not run the gate (exit 3, never treated as success)."
    exit 3
}
if ($remote -ne 0) {
    "AGENTQ-CLOUD-GATE: FAILED (remote exit $remote) - see $log"
    exit $remote
}
"AGENTQ-CLOUD-GATE: PASS (remote exit 0; gateSuites.$RepoKey = $($gateList.Count) suites on ws-$Workspace)"
exit 0
