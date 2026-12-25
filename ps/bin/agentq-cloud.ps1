<#
agentq-cloud — run one command on a devcloud warm workspace (DC-037). Job contract: spec/job.md (spec v2).

  agentq-cloud.ps1 -Ws codai -Purpose 'why' [-Lane gate] [-TimeoutMin 60] [-Repo <dir>] [-NoPatch] -- pnpm --filter @codai/common typecheck
  agentq-cloud.ps1 -Ws codai -Status          VM state + heartbeat + known shas
  agentq-cloud.ps1 -Ws codai -Suspend         suspend now (the agent also does it after idle-min)
  agentq-cloud.ps1 -Ws codai -StaleClaimMin 3 [-NoHeal]   recycle a wedged workspace, see HEAL
  agentq-cloud.ps1 -Ws codai -Purpose 'why' -AsyncResume -- <cmd>   opt-in: FILE the wake and build the
          delta while it warms; the one wait kept is at the queue point (see FLOW). Also cloudAsyncResume:true
          in bin/agentq-config.json. Default OFF = the wake is awaited before the bundle, exactly as before.

WHAT TRAVELS (git delta, never the whole tree)
  base  = HEAD of the local repo, read ONCE ($head): the bundle, the patch and the spec all name that sha,
          so a commit or an autosync that moves HEAD mid-submit cannot mix two states into one job (the
          bundle is checked to carry $head; a HEAD moved sideways submits nothing). The workspace publishes
          the shas it has (ws/<ws>/repos/<repo>.json);
          the newest one that is an ancestor of HEAD is the bundle prerequisite, so only the commits it
          lacks travel (`git bundle create <id> <known>..HEAD`). No usable known sha -> full HEAD bundle.
          That claim is a CACHE, never data: a workspace recreated, rebaked or reset keeps a checkout with
          FEWER commits than the claim still names, so the thin bundle cannot apply and the runner dies in
          its sync step with "Repository lacks these prerequisite commits: <sha>". -FullBundle ignores the
          claim and ships the whole history - the manual remedy, and what the automatic retry below uses.
  patch = working tree vs $head, untracked included, built in a TEMP index (GIT_INDEX_FILE) so the
          shared index is never touched: read-tree $head; add -A; diff --cached --binary $head.
  ATTRIBUTION (spec v2) the spec carries deltaDigest (sha256 of the exact patch bytes uploaded; of empty
          input when none) and expectTree (write-tree of that same temp index; $head^{tree} without a
          patch). A v2 runner refuses a checkout that does not match (exit 65, the command never runs) and
          binds result.json to id + sha + deltaDigest + tree. A result whose id, sha or deltaDigest is not
          this submission's is REJECTED (journal cloud-stale-result, exit 65); one from a runner older than
          v2 (no sha) is accepted on its id and journalled attribution=unattributed - or REJECTED (65) once
          config cloudRequireAttribution (true | ["<ws>", ...]) is on.
RETRY The unusable-base failure is recovered from, not reported: the claim loses the one sha this run
  proved unapplicable and the job is re-submitted ONCE with a FULL bundle (see the RETRY note at the
  failure path). -FullBundle asks for the same thing up front, without spending the failed attempt.
FLOW  resume VM if SUSPENDED/TERMINATED -> upload bundle/patch -> queue spec (written LAST) ->
  stream jobs/<id>/log -> result.json -> exit with the remote exit code.
  With -AsyncResume (cloudAsyncResume) the wake is FILED without waiting and the bundle/patch/upload
  proceed while it warms; the ONE wait kept is just before the queue entry - the point where the VM
  must actually accept the job (bounded by -AsyncResumeWaitSec / cloudAsyncResumeWaitSec). Default OFF.
HEAL  nobody claimed the job and the workspace heartbeat has not moved since the submission: the runner
  wedged across a suspend (a resume does NOT re-run the startup script, so the VM keeps the frozen
  process, looks RUNNING and never reads the queue - ws-vitals-win, 2026-11-25, five jobs, an hour).
  A reset re-runs the boot script and starts a fresh agent. The heartbeat is the evidence, never the VM
  state: it fires when the heartbeat is older than the submission (precise) or has been silent for the
  whole wait (robust to a clock skew between this machine and the workspace), and the 3 min wait is only
  a floor - the heartbeat comparison is what makes the reset safe.
  A wake THIS run performed (SUSPENDED/TERMINATED -> resume/start) shortens the FIRST wait before the
  evidence is read (-WakeFirstHealMin / cloudWakeFirstHealMin, default 0.5 min = 30 s): a resumed VM does
  not re-run its startup script, so a runner frozen across the suspend is the dominant hypothesis and a
  3 min observation window only delays the fix (measured 2026-11-27: land #5 spent 217 s of its 892 s
  landing in queue->claim, 180 s of it exactly that first window, then a 37 s reset+claim). The DECISION
  is unchanged - a live heartbeat still yields 'none' and a live peer marker still yields 'skip-peer' -
  only the wait before the SAME evidence is read shrinks; a VM that was already RUNNING keeps the floor.
  The heal is REPEATED and BOUNDED (3 attempts) with a doubling backoff (StaleClaimMin, 2x, 4x), and the
  deadline is extended to reach each attempt: a one-shot guard let a SECOND failure die at the deadline
  with "no result before deadline" (38 in the journal). -NoHeal runs exactly as before, with no heals.
  It is PAUSED while any OTHER job is in flight on the workspace. The runner writes ws/<ws>/busy for the
  whole duration of every job (job, host, at, timeoutSec, until) and clears it when the job ends; a
  client honours that before it ever touches the VM. The old heal only asked whether the CALLER's own job
  had been claimed, so a reset rebooted the whole VM out from under a peer's build (ws-codai,
  2026-11-26: a peer build killed mid-run). A marker whose own deadline (until) has already passed is a
  wedge, not a live peer, and only then may a reset proceed - the marker cannot protect a dead run.
JOURNAL  cloud-queued / cloud-done / cloud-fail in ~/.codai/coord/journal.jsonl with holdSec,
      waitSec (queue -> claimed, includes resume), lane, kind=cloud, resource cloud:<ws>, so
      `agentq metrics` shows cloud runs beside local ones.
EVIDENCE  a run that reached the workspace also leaves VERSIONED evidence in the TARGET repo, never only
      in the job bucket and a terminal buffer: the whole log as runs/<id>.log plus ONE row in the repo's
      own run journal (docs/RUNS.md or RUNS.md - an existing file only, following that table's columns,
      idempotent by job id; .gitignore is never edited). A repo without that file, or without a markdown
      table in it, gets the log and a printed notice instead of a file its conventions never asked for.
EXIT  remote exit code; 3 = timed out waiting after submit; 4 = workspace unavailable, NOTHING
  submitted (agentq falls back to local and skips this workspace until cloud-down/<ws>.json
  expires); 2 = usage. From the runner: 64 = it could not execute the work (e.g. an unsupported spec
  version); 65 = it refused a checkout that was not the submitted sha/delta/tree. 65 is also this
  client's own exit for a result.json that is not this submission's (see ATTRIBUTION). 66 = this client's
  exit for a result.json that says 0 while the log never got the runner's own `[devcloud] exit 0`
  trailer, re-read 3 x 2 s (the final upload was lost): incomplete evidence, re-run - never a pass.
#>
$Ws = 'codai'; $Purpose = $null; $Lane = 'gate'; $TimeoutMin = 60; $RepoArg = $null; $NoPatch = $false
$Status = $false; $Suspend = $false; $Json = $false; $Project = $null; $Zone = $null; $CtlProject = 'dragos-devcloud'; $NoInstall = $false
# -Prewake: ensure the named workspace is RUNNING and RETURN, without submitting a job. This is the
# primitive the alarm->agent path needs ("wake a cloud agent in a fast-started dev env"): a caller that
# was woken by an incident (or is about to queue work) warms the VM first and learns the real cost of
# doing so. It is a no-op when the VM is already RUNNING (one describe, exit 0), so calling it before
# every submit is cheap. Bounded by -PrewakeWaitSec; a wake that never reaches RUNNING exits 4
# (workspace unavailable), the same contract the submit path already uses.
$Prewake = $false; $PrewakeWaitSec = 300
$StaleClaimMin = 3; $NoHeal = $false
# -Cancel <jobid>: stop a job that is ALREADY in the pool, from the outside. The runner reads
# `jobs/<id>/cancel` both before claiming (a queued job is retired without running) and every 5 s while a
# job runs (its process tree is killed and a result is published, so the waiter ends at once instead of
# timing out). This is the primitive `jobs.ps1 kill` now uses, and it is the only way to stop a run whose
# local waiter is gone: a local kill used to leave the remote run holding the workspace for another 25 min
# (measured 2026-12-15) because one VM runs one job at a time. Exits 0 whether or not the job was found -
# a cancel is idempotent, and "there was nothing there" is a success.
$Cancel = $null
# Ship the whole history and ignore ws/<ws>/repos/<repo>.json (see WHAT TRAVELS): the manual remedy for a
# claim that names commits the workspace no longer holds, and what the automatic retry re-invokes with.
$FullBundle = $false
# The first heal wait when THIS run performed the wake (see the HEAL note in the header). Only the base
# of the doubling changes, so the attempts still pace 30 s, 1 min, 2 min instead of 3, 6, 12 min.
$WakeFirstHealMin = 0.5
# Opt-in non-blocking wake. OFF by default: the default path is untouched (the resume is awaited before
# the bundle, exactly as before). ON (-AsyncResume or cloudAsyncResume:true) files the wake and lets the
# delta build while the VM warms, with the only wait moved to the acceptance point (see Wait-VmWake).
$AsyncResume = $false; $AsyncResumeWaitSec = 600
# Rolling-24h budget guard (2026-11-30): the optional EUR cost a caller attributes to THIS run (default 0,
# i.e. the tally counts submissions but adds nothing) and the idle-suspend switch.
$CostEur = 0.0; $IdleSuspend = $false
$argv = @($args); $Rest = @()
$dd = [array]::IndexOf($argv, '--')
if ($dd -ge 0) { $Rest = @($argv | Select-Object -Skip ($dd + 1)); $argv = @($argv | Select-Object -First $dd) }
for ($i = 0; $i -lt $argv.Count; $i++) {
  $a = "$($argv[$i])"; $n = $a.TrimStart('-').ToLowerInvariant()
  $val = { if ($i + 1 -ge $argv.Count) { throw "agentq-cloud: $a needs a value" }; $script:i++; "$($argv[$script:i])" }
  switch ($n) {
    'ws' { $Ws = & $val } 'purpose' { $Purpose = & $val } 'lane' { $Lane = (& $val).ToLowerInvariant() }
    'timeoutmin' { $TimeoutMin = [int](& $val) } 'repo' { $RepoArg = & $val } 'nopatch' { $NoPatch = $true }
    'fullbundle' { $FullBundle = $true }
    'noinstall' { $NoInstall = $true } 'status' { $Status = $true } 'suspend' { $Suspend = $true } 'json' { $Json = $true }
    'prewake' { $Prewake = $true } 'prewakewaitsec' { $PrewakeWaitSec = [int](& $val) }
    'staleclaimmin' { $StaleClaimMin = [int](& $val) } 'noheal' { $NoHeal = $true }
    'cancel' { $Cancel = & $val }
    'wakefirsthealmin' { $WakeFirstHealMin = [double](& $val) }
    'asyncresume' { $AsyncResume = $true } 'asyncresumewaitsec' { $AsyncResumeWaitSec = [int](& $val) }
    'costeur' { $CostEur = [double](& $val) } 'idlesuspend' { $IdleSuspend = $true }
    'project' { $Project = & $val } 'zone' { $Zone = & $val } 'ctlproject' { $CtlProject = & $val }
    default { [Console]::Error.WriteLine("agentq-cloud: unknown argument '$a' (put the command after --)"); exit 2 }
  }
}
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

# The job registry, so a run that lands on a workspace can correct the placement of the job record it
# belongs to (link: AGENTQ_JOB_ID, set by job-run - see the note there). Dot-sourcing is how every
# other job script loads it; the library defines functions only.
. (Join-Path $PSScriptRoot 'agentq-jobs-lib.ps1')

# -Cancel <jobid>: write the cancellation marker and return, before anything touches a workspace.
# Deliberately independent of -Ws and of the registry: the marker lives at a FIXED bucket path, so a
# caller that only has the job id (which is all `jobs.ps1 kill` reads out of a log) can stop a job it
# cannot otherwise locate, and stopping work must never depend on resolving a machine.
if ($Cancel) {
  $bucket = "$CtlProject-devcloud-jobs"
  $tmp = Join-Path ([IO.Path]::GetTempPath()) "aq-cancel-$Cancel.json"
  $body = @{ at = ([DateTime]::UtcNow.ToString('o')); by = "$env:COMPUTERNAME"; reason = 'agentq-cloud -Cancel' } | ConvertTo-Json -Compress
  [IO.File]::WriteAllText($tmp, $body, (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
  $o = & gcloud storage cp $tmp "gs://$bucket/jobs/$Cancel/cancel" --quiet 2>&1
  $rc = $LASTEXITCODE
  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  if ($rc -ne 0) { [Console]::Error.WriteLine("agentq-cloud: could not cancel $Cancel ($($o -join ' '))"); exit 2 }
  # Write-Output, not the module's Out-Line: -Cancel returns before Out-Line is defined further down the
  # file, so calling it here threw "Out-Line is not recognized" AFTER the marker was written (measured).
  Write-Output "cancelled $Cancel (the runner retires it if queued, or kills it if running, and publishes a result)"
  exit 0
}

# Workspace registry: where each warm workspace lives (VM project/zone). Control plane = $CtlProject.
# Built-ins + config `cloudRegistry` ({ "<ws>": { "project": "..", "zone": ".." } }) so a new
# workspace needs no code change. vitals-win (DC-063) = Windows Server 2025 for Windows-only gates.
# An entry with "provider": "azure" is an EPHEMERAL Azure node (az-provision.ps1: project = subscription,
# zone = region, resourceGroup = its own group): it deletes itself when idle, so the client never calls a
# lifecycle op on it - its state is its heartbeat (Get-AzureNodeStatus).
$Registry = @{ codai = @{ project = 'codai-training'; zone = 'europe-west4-a' }; 'vitals-win' = @{ project = 'codai-training'; zone = 'europe-west4-a' } }
try {
  $cfgPath = if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $PSScriptRoot 'agentq-config.json' }
  if (Test-Path -LiteralPath $cfgPath) {
    $cfgObj = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    $cr = $cfgObj.PSObject.Properties['cloudRegistry']
    if ($cr -and $cr.Value) { foreach ($p in $cr.Value.PSObject.Properties) { $Registry[$p.Name] = @{ project = "$($p.Value.project)"; zone = "$($p.Value.zone)"; provider = $(if ($p.Value.PSObject.Properties['provider'] -and "$($p.Value.provider)") { "$($p.Value.provider)".ToLowerInvariant() } else { 'gce' }); resourceGroup = $(if ($p.Value.PSObject.Properties['resourceGroup']) { "$($p.Value.resourceGroup)" } else { '' }); size = $(if ($p.Value.PSObject.Properties['size']) { "$($p.Value.size)" } else { '' }); createdAt = $(if ($p.Value.PSObject.Properties['createdAt']) { "$($p.Value.createdAt)" } else { '' }) } } }
    # The switch is opt-IN either way round (arg or config): only a truthy value flips it, so a config
    # that says false never turns off an explicit -AsyncResume. Read exactly like cloudRegistry above.
    $ar = $cfgObj.PSObject.Properties['cloudAsyncResume']
    if ($ar -and ($ar.Value -eq $true -or "$($ar.Value)" -match '^(?i)true|1$')) { $AsyncResume = $true }
    $aw = $cfgObj.PSObject.Properties['cloudAsyncResumeWaitSec']
    if ($aw -and "$($aw.Value)" -match '^\d+$') { $AsyncResumeWaitSec = [int]$aw.Value }
    $wf = $cfgObj.PSObject.Properties['cloudWakeFirstHealMin']
    if ($wf -and "$($wf.Value)" -match '^\d+(\.\d+)?$') { $WakeFirstHealMin = [double]$wf.Value }
  }
} catch { [Console]::Error.WriteLine("agentq-cloud: cloudRegistry ignored ($($_.Exception.Message))") }
if (-not $Registry.ContainsKey($Ws) -and -not ($Project -and $Zone)) { [Console]::Error.WriteLine("agentq-cloud: unknown workspace '$Ws' (known: $($Registry.Keys -join ', '); or pass -Project/-Zone)"); exit 2 }
if (-not $Project) { $Project = $Registry[$Ws].project }
if (-not $Zone) { $Zone = $Registry[$Ws].zone }
$Provider = if ($Registry.ContainsKey($Ws) -and $Registry[$Ws]['provider']) { "$($Registry[$Ws]['provider'])" } else { 'gce' }
$Vm = "ws-$Ws"; $Bucket = "gs://$CtlProject-devcloud-jobs"
$Root = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
$Journal = Join-Path $Root 'journal.jsonl'
$Session = foreach ($v in $env:AGENTQ_SESSION, $env:COPILOT_SESSION_ID, $env:COPILOT_AGENT_SESSION_ID, $env:CLAUDE_SESSION_ID, $env:CODEX_SESSION_ID) { if ($v) { $v; break } }
if (-not $Session) { $Session = "term-$(try { (Get-Process -Id $PID).Parent.Id } catch { 0 })" }

# ---- rolling-24h budget guard (2026-11-30) ------------------------------------------------------
# DEVCLOUD_PROJECT_BUDGET_EUR caps a project's rolling-24h cloud spend (EUR); the per-project form is
# DEVCLOUD_PROJECT_BUDGETS ("project=eur;project=eur"). This is the CLIENT-side backstop the same key
# governs in codai's devcloud-cost-watch job: agentq-cloud records what it submits (an optional -CostEur,
# default 0) into a local rolling tally and REFUSES to submit more once the window is at the cap (exit 4
# -> agentq falls back to local unless cloudStrict). It never touches a running job; only a new submit.
function Get-CloudBudgetEur {
  if ($env:DEVCLOUD_PROJECT_BUDGETS) {
    foreach ($pair in ("$($env:DEVCLOUD_PROJECT_BUDGETS)" -split ';')) {
      $kv = $pair -split '='
      if ($kv.Count -eq 2 -and $kv[0].Trim() -eq $CtlProject) { $v = 0.0; if ([double]::TryParse($kv[1].Trim(), [ref]$v)) { return $v } }
    }
  }
  if ($env:DEVCLOUD_PROJECT_BUDGET_EUR) { $v = 0.0; if ([double]::TryParse("$($env:DEVCLOUD_PROJECT_BUDGET_EUR)".Trim(), [ref]$v)) { return $v } }
  0.0
}
function Get-CloudBudgetFile { Join-Path $Root 'cloud-budget.jsonl' }
# Sum of attributed EUR over the last 24 h, from lines this client wrote. Unreadable lines are skipped.
function Get-CloudSpend24h {
  $f = Get-CloudBudgetFile
  if (-not (Test-Path -LiteralPath $f)) { return 0.0 }
  $cut = [DateTime]::UtcNow.AddHours(-24)
  $sum = 0.0
  foreach ($ln in @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) {
    if (-not $ln) { continue }
    try { $o = $ln | ConvertFrom-Json; $at = [DateTime]::Parse("$($o.at)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime(); if ($at -ge $cut) { $sum += [double]$o.eur } } catch {}
  }
  $sum
}
function Add-CloudSpend([string]$ws, [double]$eur) {
  try { [IO.File]::AppendAllText((Get-CloudBudgetFile), ((@{ at = ([DateTime]::UtcNow).ToString('o'); ws = $ws; eur = $eur } | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false)) } catch {}
}
function Test-CloudBudgetExceeded {
  $cap = Get-CloudBudgetEur
  if ($cap -le 0) { return $false }
  (Get-CloudSpend24h) -ge $cap
}
# Idle-SUSPEND: suspend a RUNNING workspace on demand (-IdleSuspend). The runner's own devcloud-idle-min
# remains the primary mechanism (it suspends after 15 min idle); this is the explicit twin a pool
# controller or a wrapping script calls once it has decided the workspace is idle.
function Invoke-IdleSuspend([string]$state) {
  if ("$state" -eq 'RUNNING') { Invoke-VmOp suspend; Out-Line "suspend requested for $Vm (idle)"; return $true }
  Out-Line "no suspend: $Vm state=$state (not RUNNING)"
  $false
}

function Out-Line([string]$s) { [Console]::Out.WriteLine($s) }

# The heartbeat line, kept pure so a test can pin its shape. It exists because a supervisor that judges
# liveness by output+CPU (run-build.ps1's wedge watchdog) sees a wait for a remote job as a hang.
function Get-CloudBeatLine([string]$JobId, [double]$WaitMin, [int]$QuietSec, [double]$PrintedKB, [datetime]$DeadlineUtc) {
  # Format INVARIANT, deliberately: `-f` and `N1` follow the current culture, and on this ro-RO host
  # 12.5 rendered as "12,5" (measured 2026-11-28: the suite caught it), so the same wait printed a
  # different string per machine and no log reader could match it. The line is read by humans and
  # asserted by the suite, so it must not depend on the host locale.
  $ic = [System.Globalization.CultureInfo]::InvariantCulture
  $wMin = $WaitMin.ToString('0.#', $ic)
  $kb = $PrintedKB.ToString('0.0', $ic)
  "[agentq-cloud] {0} still in flight (queued {1} min ago, remote log silent {2}s, {3} KB streamed, deadline {4:HH:mm:ss}Z)" -f $JobId, $wMin, $QuietSec, $kb, $DeadlineUtc
}
# A cloud job can WEDGE mid-run: the runner streams for a while, then stops while the client keeps polling
# GCS. The heartbeat above makes that silence VISIBLE (so a wedge watchdog does not reap a healthy wait),
# but visibility does not FREE the resource: the client still holds the cap-1 verify:<repo> and
# gate:machine until the deadline, and a wedged run blocks every land behind it for up to TimeoutMin.
# MEASURED 2026-11-28: an 86-minute silent wait held verify:agentq and blocked every land. MEASURED
# 2026-12-14: a wedged job silent ~11 min held verify:codai with four lands queued behind it. So bound the
# silence: once the job HAS streamed something and then goes quiet past the threshold, abort the wait as an
# infrastructure outcome (exit 3 = timed out waiting, which the land gate already treats as NOT the topic).
# Pure, so the suite drives it. 0 (or a negative) disables it.
function Get-CloudStallAbortReason {
  param([int]$QuietSec, [bool]$Streamed, [double]$WaitedMin, [int]$AbortSec)
  if ($AbortSec -le 0) { return '' }
  if (-not $Streamed) { return '' }
  if ($QuietSec -lt $AbortSec) { return '' }
  "the run stopped logging for $([math]::Round($QuietSec / 60.0, 1)) min after streaming output (waited $([math]::Round($WaitedMin, 1)) min): the runner wedged mid-run, so the wait is aborted to free verify:<repo> and gate:machine for other lands"
}
# WHY a cloud run failed, in one line (2026-11-30). A `cloud-fail` row carried `reason` only when the run
# timed out OR the client threw; a run whose result.json DID arrive but whose command exited non-zero wrote
# NO reason at all. Measured over 7 days: 1007 of 1062 `cloud-fail` rows were empty, so neither the
# operator nor the land gate could tell a workspace that could not install from a command that genuinely
# failed - the two need opposite responses (retry the machine vs fix the branch). The runner already
# reports the phase timings, so the class is derivable: a run phase that never reached a positive duration
# means the failure was the MACHINE, not the command. Pure, so the suite can drive it with the real shapes.
function Get-CloudFailReason([int]$Exit, $Phases, [string]$Refusal = '') {
  # A run the runner REFUSED (exit 64/65 with result.reason) or a result this client rejected never ran the
  # command, so the sentence names that instead of guessing from the phases.
  if ($Refusal) { return "$Refusal (exit $Exit) - the command never ran on the submitted work, so this is the lane, not the command" }
  $ph = { param($n) if ($Phases -and $Phases.PSObject -and $Phases.PSObject.Properties[$n]) { "$($Phases.$n)" } else { '' } }
  $syn = & $ph 'sync'; $ins = & $ph 'install'; $run = & $ph 'run'
  # The runner reports tenths of a second (48.1): an integer-only test read every such run as "never ran".
  if ($run -match '^\d+(\.\d+)?$' -and [double]$run -gt 0) { return "the command ran and exited $Exit (sync $syn, install $ins, run ${run}s)" }
  $parts = @(); if ($syn) { $parts += "sync $syn" }; if ($ins) { $parts += "install $ins" }; if ($run) { $parts += "run $run" }
  $detail = if ($parts.Count) { " ($($parts -join ', '))" } else { '' }
  "the command never reached the run phase$detail - the failure was the machine, not the command (exit $Exit)"
}
# Lane spec v2 attribution (2026-12-19). Pure, so the suite drives them: the sha256 (lowercase hex) of the
# EXACT delta bytes uploaded as jobs/<id>/patch - of empty input when no patch travels, which is what a
# runner computes for a spec without one - and the verdict on a result.json read back.
function Get-CloudDeltaDigest([string]$PatchFile) {
  $bytes = [byte[]]@()
  if ($PatchFile -and (Test-Path -LiteralPath $PatchFile)) { $bytes = [IO.File]::ReadAllBytes($PatchFile) }
  [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}
function Test-CloudResultAttribution {
  # May this result.json be counted as THIS submission's outcome? Its id must be the job id; its sha and
  # deltaDigest, when it carries them, must be the ones submitted. A result without sha comes from a runner
  # older than spec v2: accepted on the id alone, reported as unattributed. A runner that refused a
  # mismatching checkout reports what it FOUND, so its refusal fails here too - with the runner's reason.
  param($Result, [string]$JobId, [string]$Sha, [string]$DeltaDigest, [bool]$Require = $false)
  $field = { param($n) $p = $Result.PSObject.Properties[$n]; if ($p -and $null -ne $p.Value) { "$($p.Value)" } else { '' } }
  $rid = & $field 'id'
  if ($rid -cne $JobId) { return [pscustomobject]@{ ok = $false; attribution = 'stale'; why = "result.id '$rid' is not job '$JobId'" } }
  $bad = @()
  $gotSha = & $field 'sha'
  if ($gotSha -and $Sha -and $gotSha -ne $Sha) { $bad += "result.sha $gotSha is not the submitted $Sha" }
  $gotDigest = & $field 'deltaDigest'
  if ($gotDigest -and $DeltaDigest -and $gotDigest -ne $DeltaDigest) { $bad += "result.deltaDigest $gotDigest is not the submitted $DeltaDigest" }
  if ($bad.Count) {
    $why = $bad -join '; '
    $reason = & $field 'reason'
    if ($reason) { $why += " (the runner: $reason)" }
    return [pscustomobject]@{ ok = $false; attribution = 'stale'; why = $why }
  }
  if (-not $gotSha) {
    $hasSha = [bool]$Result.PSObject.Properties['sha']
    $what = if ($hasSha) { 'result.sha is empty (the runner stopped before the checkout)' } else { 'result.json carries no sha (a runner older than spec v2)' }
    # -Require (config cloudRequireAttribution): only a v2 runner's own refusal (sha null, non-zero exit) passes.
    if ($Require -and -not ($hasSha -and (& $field 'exit') -ne '0')) {
      return [pscustomobject]@{ ok = $false; attribution = 'unattributed'; why = "${what}: rejected, cloudRequireAttribution is on and nothing binds this result to the submitted work" }
    }
    return [pscustomobject]@{ ok = $true; attribution = 'unattributed'; why = "${what}: accepted on the job id alone" }
  }
  [pscustomobject]@{ ok = $true; attribution = 'verified'; why = '' }
}
# F1 (2026-12-25, coordinator ba444d3f): an exit is the runner's word, the EVIDENCE is the log. Run
# 20261225-101415-437f97 (EB1, ws-codai-b2) returned result.exit 0 while the log the bucket kept stopped INSIDE the
# build-perf step: the runner's log uploads are unserialized and an older, shorter one can land last (25 of 1711 exit-0
# runs in the 7 days to that date, one of which passed a land's pre-gate). The runner ends every log with its own line
# `[devcloud] exit <n>` and appends nothing after it (cloud/runner-agent.mjs: append, flush, publish), so the log's
# LAST non-empty line must be that trailer, and it must say result.exit. Pure.
function Test-CloudEvidenceComplete([string]$Log, [int]$Exit) {
  if (-not $Log) { return [pscustomobject]@{ ok = $false; why = 'the log is empty' } }
  $trailerRe = '^\[devcloud\] exit (\d+)(?:[ \t]+\([^)\r\n]*\))?[ \t]*$'
  $lines = @($Log -split "`r?`n" | Where-Object { "$_".Trim() })
  $m = if ($lines.Count) { [regex]::Match("$($lines[-1])", $trailerRe) } else { $null }
  if (-not $m -or -not $m.Success) {
    if ([regex]::IsMatch($Log, '(?m)^\[devcloud\] exit \d+')) { return [pscustomobject]@{ ok = $false; why = "the log does not END with the runner's '[devcloud] exit' trailer (an earlier one is not the runner's last word) - the final log upload did not land" } }
    return [pscustomobject]@{ ok = $false; why = "no '[devcloud] exit' trailer in the log ($($Log.Length) chars) - the runner's final log upload did not land" }
  }
  $n = [int]$m.Groups[1].Value
  if ($n -ne $Exit) { return [pscustomobject]@{ ok = $false; why = "the log's last trailer says exit $n but result.json says exit $Exit" } }
  [pscustomobject]@{ ok = $true; why = "'[devcloud] exit $n' ends the log" }
}
# The bounded wait for a late final upload: re-read the log up to -Tries times, -DelaySec apart, until it is complete.
# -Reread returns the log text (a failure or $null is just "not yet"). Returns ok, why, the newest log and the re-reads.
function Wait-CloudEvidenceComplete([string]$Log, [int]$Exit, [scriptblock]$Reread, [int]$Tries = 3, [double]$DelaySec = 2) {
  $c = Test-CloudEvidenceComplete -Log $Log -Exit $Exit
  $n = 0
  while (-not $c.ok -and $n -lt $Tries) {
    if ($DelaySec -gt 0) { Start-Sleep -Milliseconds ([int]($DelaySec * 1000)) }
    $n++
    $fresh = $null
    try { $fresh = & $Reread } catch { $fresh = $null }
    if ($fresh -and "$fresh".Length -ge "$Log".Length) { $Log = "$fresh" }
    $c = Test-CloudEvidenceComplete -Log $Log -Exit $Exit
  }
  [pscustomobject]@{ ok = $c.ok; why = $c.why; log = $Log; rereads = $n }
}
function Write-Journal([hashtable]$e) {
  # `ts` MUST be ISO-8601 UTC: ONE non-ISO value poisons every reader (2026-11-29). This writer stamps
  # its own time; a caller-supplied non-ISO `ts` is kept under `stamp`, never written as `ts`.
  if ($e.ContainsKey('ts')) { $t = "$($e.ts)"; if ($t -and $t -notmatch '^\d{4}-\d{2}-\d{2}T' -and -not $e.ContainsKey('stamp')) { $e.stamp = $t } }
  $e.ts = [DateTime]::UtcNow.ToString('o'); $e.session = $Session
  $line = $e | ConvertTo-Json -Compress -Depth 6
  $m = [Threading.Mutex]::new($false, "Global\agentq-journal$(if ($env:AGENTQ_HOME) { '-' + ($env:AGENTQ_HOME.ToLowerInvariant() -replace '[^a-z0-9]', '_') })")
  try { try { [void]$m.WaitOne(5000) } catch [Threading.AbandonedMutexException] {}; [IO.File]::AppendAllText($Journal, $line + "`n", [Text.UTF8Encoding]::new($false)) }
  finally { try { $m.ReleaseMutex() } catch {}; $m.Dispose() }
}
# ---- evidence in the target repo (the run's own log, in the repo, forever) ----------------------
# A gate result lived only in gs://<ctl>-devcloud-jobs/jobs/<id>/log and in a terminal buffer, so it was
# an assertion rather than evidence: it could not be cited afterwards and it was not in the tree the run
# was about. These helpers put it where the repo keeps results - runs/<id>.log plus ONE row in the
# repo's own run journal - and are deliberately SELF-CONTAINED (no caller's script scope): the suite
# tests/test-cloud-evidence.ps1 extracts these definitions from THIS file by AST and drives them
# directly, so a rename or a reference to something outside them fails the suite.
function Get-RunJournalRowField {
  # StrictMode-proof field read: a missing field must read as empty, never throw.
  param($Row, [string]$Name)
  $p = $Row.PSObject.Properties[$Name]
  if ($p) { "$($p.Value)" } else { '' }
}
function Get-RunJournalTable([string]$Path) {
  # The FIRST markdown table of the file. Its header cells are the columns the row must follow; the shape
  # in use here is `| date | job id | region | expected cost | actual | state | purpose |`
  # (arc-prize-2027, hadamard-next). Last = the file index of that table's last row, because the new row
  # goes there and never at end-of-file: a repo may keep prose or a second table below the first one.
  $raw = [IO.File]::ReadAllText($Path)
  $lines = @($raw -split "`r?`n")
  for ($i = 0; $i + 1 -lt $lines.Count; $i++) {
    $h = $lines[$i].Trim()
    if ($h -notmatch '^\|.*\|$') { continue }
    if ($lines[$i + 1].Trim() -notmatch '^\|[\s:\-|]+\|$') { continue }
    $cols = @($h.Trim('|') -split '\|' | ForEach-Object { $_.Trim() })
    if ($cols.Count -lt 2) { continue }
    $last = $i + 1
    while ($last + 1 -lt $lines.Count -and $lines[$last + 1].Trim() -match '^\|') { $last++ }
    return [pscustomobject]@{ Header = $i; Last = $last; Columns = $cols; Lines = $lines; Raw = $raw }
  }
  $null
}
function ConvertTo-RunJournalValue([string]$Column, $Row) {
  # One cell per column NAME, by keyword: the repo's header decides the order and the wording, this
  # decides only the content. An unmatched column stays empty rather than being filled with an invention;
  # whatever the columns left out is appended to the last cell by New-RunJournalRow.
  $n = "$Column".ToLowerInvariant()
  if ($n -match '\bdate\b|\bwhen\b|\bday\b') { return (Get-RunJournalRowField $Row 'Date') }
  if ($n -match '\bjob\b|\bid\b') { return (Get-RunJournalRowField $Row 'Job') }
  if ($n -match '\bregion\b|\bhost\b|\bmachine\b|\bvm\b|\bwhere\b|\btarget\b|\bzone\b|\bproject\b') { return (Get-RunJournalRowField $Row 'Region') }
  if ($n -match '\bcost\b|\beur\b|\bprice\b|\bspend\b|\bbudget\b|\bbill\b|\bactual\b|\bexpected\b') { return (Get-RunJournalRowField $Row 'Cost') }
  if ($n -match '\bstate\b|\bstatus\b|\bexit\b|\bresult\b|\boutcome\b|\bverdict\b|\bcode\b') { return (Get-RunJournalRowField $Row 'State') }
  if ($n -match '\bpurpose\b|\bwhat\b|\bwhy\b|\bdesc\w*\b|\bnote\w*\b|\bcomm\w*\b|\blog\b|\bevid\w*\b|\bartefact\w*\b|\bartifact\w*\b') { return (Get-RunJournalRowField $Row 'Purpose') }
  ''
}
function New-RunJournalRow($Table, $Row) {
  $cells = @(@($Table.Columns) | ForEach-Object { ConvertTo-RunJournalValue $_ $Row })
  # The contract, whatever the header says: a row that does not name the job cannot be deduplicated and a
  # row without the log path is not evidence. Anything the columns left out is appended to the last cell,
  # so an unfamiliar header still yields a usable row.
  $facts = @()
  $fp = $Row.PSObject.Properties['Facts']
  if ($fp) { $facts = @($fp.Value) }
  $missing = @($facts | Where-Object { $_ -and -not (($cells -join ' ').Contains("$_")) })
  if ($missing.Count) {
    $last = "$($cells[$cells.Count - 1])"
    $cells[$cells.Count - 1] = $(if ($last) { $last + '; ' } else { '' }) + ($missing -join '; ')
  }
  # a pipe or a newline in a value would break the row open, so both are written the way a markdown table
  # reads them back
  $cells = @($cells | ForEach-Object { ("$_" -replace '\r?\n', ' ' -replace '\s{2,}', ' ').Trim() -replace '\|', '\|' })
  '| ' + ($cells -join ' | ') + ' |'
}
function Add-RunJournalRow([string]$Path, [string]$JobId, [string]$RowText) {
  $t = Get-RunJournalTable $Path
  if (-not $t) { return [pscustomobject]@{ Added = $false; Reason = "no markdown table in $Path" } }
  $lines = @($t.Lines)
  for ($i = $t.Header; $i -le $t.Last; $i++) { if ($lines[$i].Contains($JobId)) { return [pscustomobject]@{ Added = $false; Reason = "job $JobId is already rowed in $Path" } } }
  $tail = @()
  if ($t.Last + 1 -lt $lines.Count) { $tail = @($lines[($t.Last + 1)..($lines.Count - 1)]) }
  $out = @($lines[0..$t.Last]) + @($RowText) + $tail
  # the file's own line endings and BOM are kept: a rewritten journal must not show up as a whole-file
  # diff next to the one row it gained
  $eol = if ($t.Raw.Contains("`r`n")) { "`r`n" } else { "`n" }
  $bytes = [IO.File]::ReadAllBytes($Path)
  $bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191)
  [IO.File]::WriteAllText($Path, (@($out) -join $eol), (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $bom))
  [pscustomobject]@{ Added = $true; Reason = '' }
}
function Save-CloudEvidence {
  # After a run that reached the workspace: the whole log as runs/<id>.log and one row in the repo's run
  # journal. Never a file the repo did not ask for, never fatal to the run (the caller wraps it), and
  # idempotent by job id - a re-run of the same gate must not grow the journal.
  param(
    [Parameter(Mandatory = $true)][string]$RepoDir,
    [Parameter(Mandatory = $true)][string]$JobId,
    [string]$Log = '', [int]$ExitCode = 0, [double]$TotalSec = 0, [string]$Purpose = '',
    [string]$Lane = '', [string]$Region = '', [string]$Command = '', [string]$Date = '',
    [string]$AlsoDir = ''
  )
  if (-not (Test-Path -LiteralPath $RepoDir)) { throw "cloud evidence: $RepoDir does not exist" }
  if (-not $JobId) { throw 'cloud evidence: a job id is required' }
  $rel = "runs/$JobId.log"
  $runsDir = Join-Path $RepoDir 'runs'
  if (-not (Test-Path -LiteralPath $runsDir)) { New-Item -ItemType Directory -Force -Path $runsDir | Out-Null }
  $logPath = Join-Path $runsDir "$JobId.log"
  $text = "$Log"
  if (-not $text.Trim()) { $text = "# no log object was streamed for job $JobId`n" }
  [IO.File]::WriteAllText($logPath, $text, (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
  $res = [pscustomobject]@{ job = $JobId; logPath = $logPath; logRelative = $rel; logBytes = ([IO.FileInfo]$logPath).Length
    logWritten = $true; runsIgnored = $false; journalPath = ''; journalRow = ''; journalAdded = $false; journalSkipped = '' }
  # `runs/` being ignored is REPORTED, never fixed: an agent must not edit a repo's .gitignore, and
  # evidence nobody commits is evidence nobody can cite.
  if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
    $prevEap = $ErrorActionPreference
    try { $ErrorActionPreference = 'Continue'; & git -C $RepoDir check-ignore -q -- $rel 2>$null; $res.runsIgnored = ($LASTEXITCODE -eq 0) }
    finally { $ErrorActionPreference = $prevEap }
  }
  $journal = ''
  foreach ($cand in @((Join-Path $RepoDir 'docs\RUNS.md'), (Join-Path $RepoDir 'RUNS.md'))) { if (Test-Path -LiteralPath $cand) { $journal = $cand; break } }
  if (-not $journal) { $res.journalSkipped = 'no docs\RUNS.md or RUNS.md in this repo - no journal row appended'; return $res }
  $res.journalPath = $journal
  $t = Get-RunJournalTable $journal
  if (-not $t) { $res.journalSkipped = "no markdown table in $journal"; return $res }
  if (-not $Date) { $Date = [DateTime]::UtcNow.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
  $total = ([math]::Round($TotalSec, 1)).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
  $state = if ($ExitCode -lt 0) { 'CLIENT-FAIL' } elseif ($ExitCode -eq 0) { 'DONE' } else { 'FAILED' }
  $why = "$Purpose"
  if ($Lane) { $why += " (lane $Lane)" }
  if ("$Command".Trim()) { $why += '; `' + "$Command".Trim() + '`' }
  $why += "; log $rel"
  $row = [pscustomobject]@{ Date = $Date; Job = $JobId
    Region = $(if ($Region) { $Region } else { 'unknown' })
    Cost = '0 EUR marginal (fleet workspace VM, already up)'
    State = '{0}, exit {1}, total {2} s' -f $state, $ExitCode, $total
    Purpose = $why.Trim()
    Facts = @($JobId, "log $rel", "exit $ExitCode", "total $total s") }
  $res.journalRow = New-RunJournalRow $t $row
  $add = Add-RunJournalRow $journal $JobId $res.journalRow
  $res.journalAdded = $add.Added
  $res.journalSkipped = $add.Reason
  # 2026-12-10 (proposal 20261203-agentqcloud-evidence): the RUNS.md table is a GENERATED view; the file a
  # repo's `journal_runs.py --check` actually reads is `runs/cloud-jobs.jsonl`. Append the same fact there
  # too so the source of truth gains the row without a separate regeneration step. OPT-IN per repo: only
  # when the jsonl already exists (never create it), never fatal, and never touches the RUNS.md view.
  $res | Add-Member -NotePropertyName journalJsonlPath -NotePropertyValue '' -Force
  $res | Add-Member -NotePropertyName journalJsonlAdded -NotePropertyValue $false -Force
  try {
    $jcand = Join-Path $RepoDir 'runs\cloud-jobs.jsonl'
    if (Test-Path -LiteralPath $jcand) {
      $jrow = [ordered]@{ date = $Date; job_id = $JobId
        region = $(if ($Region) { $Region } else { 'unknown' })
        purpose = "$Purpose"; state = ('cloud (exit {0})' -f $ExitCode)
        actual_cost = ''; expected_cost = ''; name = ''; source = 'agentq-cloud-journal' }
      $jline = ($jrow | ConvertTo-Json -Compress)
      [IO.File]::AppendAllText($jcand, $jline + "`n", (New-Object Text.UTF8Encoding $false))
      $res.journalJsonlPath = $jcand
      $res.journalJsonlAdded = $true
    }
  } catch { }
  # A SECOND journal target (2026-12-03). The land's pre-gate runs the repo gate inside a slot it RENTS,
  # and the land publishes exactly the tree the gate judged - so the gate's own row is written into the
  # rented slot and is one land behind by construction. When the caller names its own tree here, the same
  # row is written there too, so the agent can fold it in with a docs-only commit instead of it being
  # stranded in a slot nobody reads. Same row text, same helper: it is the same job. Never fatal.
  if (-not $AlsoDir) { $AlsoDir = "$env:AGENTQ_JOURNAL_ALSO" }
  $res | Add-Member -NotePropertyName journalAlsoPath -NotePropertyValue '' -Force
  $res | Add-Member -NotePropertyName journalAlsoAdded -NotePropertyValue $false -Force
  $res | Add-Member -NotePropertyName journalAlsoSkipped -NotePropertyValue '' -Force
  if ("$AlsoDir".Trim()) {
    $aj = ''
    foreach ($cand in @((Join-Path $AlsoDir 'docs\RUNS.md'), (Join-Path $AlsoDir 'RUNS.md'))) {
      if (Test-Path -LiteralPath $cand) { $aj = (Resolve-Path -LiteralPath $cand).Path; break }
    }
    if (-not $aj) { $res.journalAlsoSkipped = "no docs\RUNS.md or RUNS.md in $AlsoDir" }
    elseif ($aj -eq (Resolve-Path -LiteralPath $journal).Path) { $res.journalAlsoSkipped = 'the second journal target is the one already written' }
    else {
      $a2 = Add-RunJournalRow $aj $JobId $res.journalRow
      $res.journalAlsoPath = $aj
      $res.journalAlsoAdded = $a2.Added
      $res.journalAlsoSkipped = $a2.Reason
    }
  }
  $res
}
# ---- heal policy (pure: ps/tests/test-agentq-cloud-heal.ps1 drives these directly) ----------------
function Get-HealBackoffMin {
  # The wait, in minutes, before the (HealsDone+1)th heal: the first interval, then double (3, 6, 12 with
  # the default -StaleClaimMin 3). A heal is not a retry loop - the doubling is what keeps a genuinely
  # slow workspace from being reset every three minutes while still eventually healing a wedged one.
  param([int]$HealsDone = 0, [double]$FirstMin = 3)
  if ($FirstMin -le 0) { return 0 }
  [double]($FirstMin * [math]::Pow(2, [math]::Max(0, $HealsDone)))
}
function Get-HealFirstIntervalMin {
  # The BASE of the doubling above (the 3 in 3, 6, 12) - short ONLY when THIS run performed the wake.
  # A resumed VM does not re-run its startup script, so a heartbeat that predates our own queue entry is
  # the signature of a runner frozen across the suspend, and the full -StaleClaimMin window is dead wait:
  # measured 2026-11-27, land #5 spent 217 s in queue->claim, 180 s of it exactly that window and 37 s of
  # reset+claim. A VM this run did NOT wake keeps the conservative floor, because a peer's long job there
  # is indistinguishable from a wedge until its own marker says otherwise (Test-CloudPeerBusy still owns
  # that decision - this only decides how long we look before asking).
  param([bool]$Resumed = $false, [double]$WakeFirstHealMin = 0.5, [double]$StaleClaimMin = 3)
  if ($Resumed) { return $WakeFirstHealMin }
  return $StaleClaimMin
}
function Test-CloudPeerBusy {
  # True when ANOTHER job is in flight on this workspace. The runner publishes ws/<ws>/busy while it runs
  # a job ({job, host, at, timeoutSec, until}); a marker that names THIS job is not a peer, and a marker
  # whose own deadline (until, or at+timeoutSec) has passed is not a live peer either - a run that outlived
  # the timeout it was given is a wedge, and only then may a reset proceed. THIS is the guard that stops
  # one client from rebooting the VM out from under a peer's run: the old heal only ever asked whether the
  # CALLER's own job had been claimed, so a reset killed a peer's build (ws-codai, 2026-11-26).
  param([object]$Marker = $null, [string]$SelfJobId = '', [object]$Now = $null, [double]$GraceMin = 5)
  if ($null -eq $Marker) { return $false }
  if ($Marker -is [string]) { if (-not "$Marker".Trim()) { return $false }; try { $Marker = ($Marker | ConvertFrom-Json) } catch { return $false } }
  if ($null -eq $Marker) { return $false }
  if ($Marker -is [System.Collections.IDictionary]) { $Marker = [pscustomobject]$Marker }   # a dictionary/hashtable marker reads like the JSON one
  $job = ''
  if ($Marker.PSObject.Properties['job']) { $job = "$($Marker.job)" }
  if ($SelfJobId -and $job -eq $SelfJobId) { return $false }
  $until = $null
  if ($Marker.PSObject.Properties['until'] -and $Marker.until) { try { $until = ([DateTime]$Marker.until).ToUniversalTime() } catch { $until = $null } }
  if (-not $until) {
    $at = $null
    if ($Marker.PSObject.Properties['at'] -and $Marker.at) { try { $at = ([DateTime]$Marker.at).ToUniversalTime() } catch { $at = $null } }
    $ts = 0
    if ($Marker.PSObject.Properties['timeoutSec'] -and $Marker.timeoutSec) { $ts = [int]$Marker.timeoutSec }
    if ($at -and $ts -gt 0) { $until = $at.AddSeconds($ts) }
    elseif ($at) { $until = $at.AddMinutes([math]::Max($GraceMin, 1)) }
  }
  if (-not $until) { return $false }   # no readable time at all: not evidence of a peer, so it never blocks a heal
  if (-not $Now) { $Now = [DateTime]::UtcNow }
  return (([DateTime]$Now).ToUniversalTime() -lt $until.AddMinutes([math]::Max($GraceMin, 0)))
}
function Get-CloudHealDecision {
  # The ONE place that decides whether this client may reset/resume the workspace while its OWN job is
  # still unclaimed. Pure: it reads only the evidence it is handed, so the whole policy (repeated bounded
  # backoff, peer-in-flight guard, attempt cap) is provable offline. action:
  #   none      - nothing to do (heal disabled, already claimed, heartbeat live, or no VM action)
  #   wait      - the backoff for this attempt has not elapsed
  #   cap       - the heal budget is spent: the workspace is NEVER reset again
  #   skip-peer - ANOTHER job is in flight: NEVER reset, keep waiting (journaled as cloud-heal-skipped)
  #   act       - stale and idle: the caller reads the VM state and resets/resumes
  param(
    [bool]$NoHeal = $false, [bool]$Claimed = $false,
    [int]$HealCount = 0, [int]$HealMax = 3,
    [double]$SinceCursorMin = 0, [double]$FirstIntervalMin = 3,
    [object]$HeartbeatAgeSec = $null, [bool]$HeartbeatOlderThanQueue = $false,
    [bool]$PeerBusy = $false
  )
  if ($NoHeal) { return @{ action = 'none'; reason = 'heal disabled (-NoHeal)' } }
  if ($Claimed) { return @{ action = 'none'; reason = 'the job was claimed' } }
  if ($HealMax -le 0 -or $HealCount -ge $HealMax) { return @{ action = 'cap'; reason = ('heal budget spent ({0}/{1})' -f $HealCount, $HealMax) } }
  $due = Get-HealBackoffMin -HealsDone $HealCount -FirstMin $FirstIntervalMin
  if ($SinceCursorMin -lt $due) { return @{ action = 'wait'; intervalMin = $due; reason = ('backoff not elapsed: {0:N1}m < {1:N1}m' -f $SinceCursorMin, $due) } }
  $hb = $null
  if ($null -ne $HeartbeatAgeSec -and "$HeartbeatAgeSec" -ne '') { $hb = [double]$HeartbeatAgeSec }
  $stale = $HeartbeatOlderThanQueue -or ($null -ne $hb -and $hb -gt ($FirstIntervalMin * 60))
  if (-not $stale) { return @{ action = 'none'; intervalMin = $due; reason = 'the heartbeat is live' } }
  if ($PeerBusy) { return @{ action = 'skip-peer'; intervalMin = $due; reason = 'another job is in flight on this workspace' } }
  return @{ action = 'act'; intervalMin = $due; reason = 'the workspace is stale and idle' }
}
function Get-PrewakeAction {
  # Pure: the lifecycle op that WAKES a VM in the given state, so the whole decision is provable
  # offline. 'none' = already RUNNING (nothing to do); 'resume' = SUSPENDED; 'start' = TERMINATED or
  # STOPPED; 'wait' = a transient state that must settle first (SUSPENDING/STAGING/PROVISIONING/REPAIRING
  # and anything unrecognised). An unknown status is 'wait', never an op - issuing a lifecycle call on a
  # state we do not understand is exactly how a wake turns into a second fault.
  param([string]$Status)
  switch -Regex (("$Status").Trim().ToUpperInvariant()) {
    '^RUNNING$' { return 'none' }
    '^SUSPENDED$' { return 'resume' }
    '^(TERMINATED|STOPPED|STOPPING)$' { return 'start' }
    default { return 'wait' }
  }
}
function Get-AzureNodeStatus {
  # Pure: the state of an EPHEMERAL Azure node, read from the heartbeat its runner publishes every 30 s,
  # because the client holds no Azure credential and calls no lifecycle op on such a node. RUNNING while it
  # beats; DELETING once it announced its own deletion (the object outlives the node, so this also reads
  # 'gone for good'); STALE when it stopped beating; GONE when there is no readable heartbeat at all - unless
  # the node was created less than BootMin ago (registry createdAt): then it is PROVISIONING, still booting,
  # and a job may be queued to it exactly like to a GCE VM that is starting. A heartbeat OLDER than createdAt
  # was written by a previous node of the same name and is ignored.
  param($Heartbeat, [datetime]$Now = [DateTime]::UtcNow, [int]$StaleSec = 300, [string]$CreatedAt = '', [int]$BootMin = 25)
  $created = $null
  if ($CreatedAt) { try { $created = ([DateTime]::Parse($CreatedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime() } catch { $created = $null } }
  $booting = ($null -ne $created) -and (($Now.ToUniversalTime() - $created).TotalMinutes -lt $BootMin)
  $none = $(if ($booting) { 'PROVISIONING' } else { 'GONE' })
  if ($Heartbeat -is [string]) { if (-not "$Heartbeat".Trim()) { return $none }; try { $Heartbeat = $Heartbeat | ConvertFrom-Json } catch { return $none } }
  if (-not $Heartbeat) { return $none }
  $at = $null
  if ($Heartbeat.PSObject.Properties['at'] -and $Heartbeat.at) { try { $at = ([DateTime]$Heartbeat.at).ToUniversalTime() } catch { $at = $null } }
  if ($at -and $created -and $at -lt $created) { return $none }
  if ($Heartbeat.PSObject.Properties['state'] -and "$($Heartbeat.state)" -eq 'deleting') { return 'DELETING' }
  if (-not $at) { return $none }
  if (($Now.ToUniversalTime() - $at).TotalSeconds -gt $StaleSec) { return 'STALE' }
  'RUNNING'
}
# Transport: GCS JSON API + Compute REST with ONE gcloud access token. A gcloud process costs
# 4-5 s on this machine (measured 2026-10-12), and a job made ~15 of them (83 s "upload").
$script:Tok = $null; $script:TokAt = [DateTime]::MinValue
# The token is cached DPAPI-encrypted (CurrentUser) for 40 min: `gcloud auth print-access-token`
# alone costs ~4 s. Never printed; the file is unreadable to other users.
$TokFile = Join-Path $Root 'cloud-token.dpapi'
function Get-Token {
  if ($script:Tok -and ([DateTime]::UtcNow - $script:TokAt).TotalMinutes -lt 40) { return $script:Tok }
  try {
    if ((Test-Path -LiteralPath $TokFile) -and ([DateTime]::UtcNow - (Get-Item -LiteralPath $TokFile).LastWriteTimeUtc).TotalMinutes -lt 40) {
      $script:Tok = [Net.NetworkCredential]::new('', ((Get-Content -LiteralPath $TokFile -Raw).Trim() | ConvertTo-SecureString)).Password
      $script:TokAt = (Get-Item -LiteralPath $TokFile).LastWriteTimeUtc
      if ($script:Tok) { return $script:Tok }
    }
  } catch {}
  $script:Tok = ((& gcloud auth print-access-token 2>$null) | Out-String).Trim(); $script:TokAt = [DateTime]::UtcNow
  if (-not $script:Tok) { throw 'gcloud auth print-access-token failed (gcloud auth login)' }
  try { [IO.File]::WriteAllText($TokFile, (ConvertTo-SecureString $script:Tok -AsPlainText -Force | ConvertFrom-SecureString)) } catch {}
  $script:Tok
}
$script:Http = [Net.Http.HttpClient]::new(); $script:Http.Timeout = [TimeSpan]::FromMinutes(30)
$BucketName = "$CtlProject-devcloud-jobs"
# A HARD wall-clock bound per HTTP call, because HttpClient.Timeout alone did NOT hold: measured
# 2026-12-17, a probe run parked 2 h 30 min on ONE established socket to Google (pid alive, 0 child
# processes, 20 s CPU, not one object written, no error) while `GetAwaiter().GetResult()` waited and the
# 30-min Timeout never fired - sync-over-async starves the timer that would fire it. Task.Wait(TimeSpan)
# is CLR-side and cannot be starved, so every call is bounded HERE and a stall is an ERROR the catch
# turns into exit 4, never a park. AGENTQ_HTTP_STALL_SEC overrides the bound (uploads get the larger one).
$script:HttpStallSec = 120
if ($env:AGENTQ_HTTP_STALL_SEC) { try { $n = [int]$env:AGENTQ_HTTP_STALL_SEC; if ($n -ge 10 -and $n -le 3600) { $script:HttpStallSec = $n } } catch {} }
$script:HttpUploadStallSec = if ($script:HttpStallSec -gt 120) { $script:HttpStallSec } else { 300 }
function Await-Http($task, [int]$Sec, [string]$what) {
  if (-not $task.Wait([TimeSpan]::FromSeconds($Sec))) { throw "http stalled ${Sec}s: $what answered nothing (bounded on purpose: an unbounded wait here parked a run 2.5 h on a dead socket)" }
  $task.Result
}
function Invoke-Api([string]$method, [string]$url, $content = $null, [int]$StallSec = 0) {
  if ($StallSec -le 0) { $StallSec = if ($null -ne $content) { $script:HttpUploadStallSec } else { $script:HttpStallSec } }
  for ($try = 0; $try -lt 2; $try++) {
    $cts = [System.Threading.CancellationTokenSource]::new()
    $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($method), $url)
    try {
      $req.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', (Get-Token))
      if ($null -ne $content) { $req.Content = $content }
      $r = Await-Http ($script:Http.SendAsync($req, $cts.Token)) $StallSec "$method $url"
      $body = Await-Http ($r.Content.ReadAsStringAsync()) $StallSec "the body of $method $url"
      # 401 = cached token expired/revoked early: drop it and retry once (body-less requests only;
      # an upload stream is already consumed).
      if ([int]$r.StatusCode -eq 401 -and $try -eq 0 -and $null -eq $content) { $script:Tok = $null; Remove-Item -LiteralPath $TokFile -ErrorAction SilentlyContinue; continue }
      if ([int]$r.StatusCode -eq 401) { Remove-Item -LiteralPath $TokFile -ErrorAction SilentlyContinue }
      return [pscustomobject]@{ code = [int]$r.StatusCode; body = $body }
    } catch {
      try { $cts.Cancel() } catch {}
      throw
    } finally { $cts.Dispose(); $req.Dispose() }
  }
}
function Read-Obj([string]$name) {
  $r = Invoke-Api GET "https://storage.googleapis.com/storage/v1/b/$BucketName/o/$([uri]::EscapeDataString($name))?alt=media"
  if ($r.code -eq 200) { return $r.body }; if ($r.code -eq 404) { return $null }; throw "GCS GET $name -> $($r.code) $($r.body)"
}
function Write-Obj([string]$name, [string]$file, [string]$type = 'application/octet-stream') {
  # A media upload is idempotent (same object name), so a stalled socket is retried ONCE with a FRESH
  # stream: a consumed FileStream cannot be replayed, and this upload is what parked the run of
  # 2026-12-17 (0 bytes written, no error). The bound itself lives in Invoke-Api.
  $url = "https://storage.googleapis.com/upload/storage/v1/b/$BucketName/o?uploadType=media&name=$([uri]::EscapeDataString($name))"
  for ($try = 0; $try -lt 2; $try++) {
    $fs = [IO.File]::OpenRead($file)
    try {
      $c = [Net.Http.StreamContent]::new($fs); $c.Headers.ContentType = [Net.Http.Headers.MediaTypeHeaderValue]::Parse($type)
      $r = Invoke-Api POST $url $c
    } catch {
      if ($try -ge 1) { throw }
      Out-Line ("[agentq-cloud] upload of $name stalled, retrying once: $($_.Exception.Message)")
      continue
    } finally { $fs.Dispose() }
    if ($r.code -ne 200) { throw "GCS PUT $name -> $($r.code) $($r.body)" }
    return
  }
}
$VmUrl = "https://compute.googleapis.com/compute/v1/projects/$Project/zones/$Zone/instances/$Vm"
function Get-VmStatus { if ($Provider -eq 'azure') { return (Get-AzureNodeStatus -Heartbeat (Read-Obj "ws/$Ws/heartbeat") -CreatedAt "$($Registry[$Ws]['createdAt'])") }; $r = Invoke-Api GET "$VmUrl`?fields=status"; if ($r.code -ne 200) { throw "compute GET $Vm -> $($r.code) $($r.body)" }; ($r.body | ConvertFrom-Json).status }
function Invoke-VmOp([string]$op) { if ($Provider -eq 'azure') { throw "azure node $Vm is ephemeral: no '$op' (it deletes itself when idle; the autoscaler replaces it)" }; $r = Invoke-Api POST "$VmUrl/$op"; if ($r.code -ne 200) { throw "compute $op $Vm -> $($r.code) $($r.body)" } }
# FILE a VM lifecycle op (resume/start) without waiting for the response, so the delta build and the
# uploads run while the VM warms. The request is in flight the moment SendAsync returns; the caller parks
# the handle and awaits it once, at the acceptance point (Wait-VmWake). Used only by -AsyncResume.
function Start-VmOpAsync([string]$op) {
  $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new('POST'), "$VmUrl/$op")
  $req.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', (Get-Token))
  [pscustomobject]@{ op = $op; req = $req; task = $script:Http.SendAsync($req) }
}
# The ONE wait the async path keeps, placed at the acceptance point - just before the queue entry, the
# instant the VM must actually take the job. It exists so a job is never queued to a VM that stays
# suspended (no blind upload to a sleeping workspace) and so a rejected/slow wake is a CLEAR error rather
# than a silent wait to the deadline: await the filed op (surfacing its own HTTP status), then confirm
# RUNNING. Bounded by -AsyncResumeWaitSec / cloudAsyncResumeWaitSec; a timeout throws and the caller
# exits "4 = workspace unavailable, NOTHING submitted" - the existing contract, unchanged.
function Wait-VmWake($wake, [int]$TimeoutSec) {
  if (-not $wake) { return }
  try {
    if (-not $wake.task.Wait([TimeSpan]::FromSeconds($TimeoutSec))) { throw "compute $($wake.op) $Vm did not answer within ${TimeoutSec}s" }
    $r = $wake.task.Result
    try { if ([int]$r.StatusCode -ne 200) { throw "compute $($wake.op) $Vm -> $([int]$r.StatusCode) $($r.Content.ReadAsStringAsync().GetAwaiter().GetResult())" } } finally { $r.Dispose() }
  } finally { $wake.req.Dispose() }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
    if ((Get-VmStatus) -eq 'RUNNING') { Out-Line ("[agentq-cloud] {0} RUNNING after {1:N0}s (async wake; the wait was moved to the queue point)" -f $Vm, $sw.Elapsed.TotalSeconds); return }
    Start-Sleep -Seconds 5
  }
  throw "$Vm did not reach RUNNING within ${TimeoutSec}s of the async resume"
}
function Read-Gcs([string]$uri) { Read-Obj ($uri -replace "^gs://$BucketName/", '') }

# ---- read-only devcloud status (ADR 0050): the surface Vitals calls ------------------------------
# `-Status -Json` prints ONE JSON document on stdout - every workspace in the registry, its VM state,
# heartbeat age and queue depth, plus the list of workspaces whose live state could not be measured.
# Read-only by construction: only `gcloud compute instances describe` and `gcloud storage cat|ls`, never
# a suspend/resume/reset/submit and never a journal write. A figure that cannot be measured is $null,
# NEVER 0: an absent heartbeat and a heartbeat of 0 s are different facts (agentq/vitals AGENTS.md).
# The total function order is fixed (v, at, workspaces, unavailable) so a consumer can pin a schema.
function Get-DevcloudHeartbeat([string]$ws) {
  # No object -> $null (the caller records it in `unavailable`); a present but unparseable object is
  # also $null, because a heartbeat nobody can read is a heartbeat nobody has.
  $raw = ''
  try { $raw = @(& gcloud storage cat "$Bucket/ws/$ws/heartbeat" 2>$null) -join "`n" } catch { $raw = '' }
  if (-not "$raw".Trim()) { return $null }
  try { return ($raw | ConvertFrom-Json) } catch { return $null }
}
function Get-DevcloudQueueDepth([string]$ws) {
  # One object per queued job; the count is a real measurement, so an empty queue is 0. A listing that
  # fails is $null (not measured), never 0 - the same rule the heartbeat follows.
  try { return [int]@(& gcloud storage ls "$Bucket/ws/$ws/queue/" 2>$null | Where-Object { $_ -and "$_".Trim() }).Count } catch { return $null }
}
function Get-DevcloudWorkspaceRow([string]$ws, [string]$project, [string]$zone, [string]$provider = 'gce', [string]$size = '') {
  if (-not $provider) { $provider = 'gce' }
  $vm = "ws-$ws"
  $why = @()
  $hb = Get-DevcloudHeartbeat $ws
  if (-not $hb) { $why += "no heartbeat at ws/$ws/heartbeat (the agent publishes one every 30 s)" }

  # VM state, read-only. A describe that fails (unknown ws, no permission) leaves the state UNKNOWN and
  # is reported in `unavailable` rather than being guessed from the heartbeat.
  $vst = ''
  $vmt = $null
  if ($provider -eq 'azure') {
    # An ephemeral Azure node has no describe the client may call: its heartbeat is its state, and a node that
    # announced its own deletion reads as stopped. Its size is the one az-provision recorded in the registry.
    if ((Get-AzureNodeStatus -Heartbeat $hb) -eq 'DELETING') { $vst = 'TERMINATED' }
    if ($size) { $vmt = $size }
  } else { try {
    $vj = @(& gcloud compute instances describe $vm --project $project --zone $zone --format=json 2>$null) -join "`n"
    if ("$vj".Trim()) {
      $vobj = $vj | ConvertFrom-Json
      $vst = [string]$vobj.status
      # The last segment of the machine-type self-link ('c4d-standard-16'): what a cost reader
      # needs, and a fact only the describe carries - a VM's state alone cannot price it.
      if ($vobj.machineType) { $vmt = [string]($vobj.machineType -split '/')[-1] }
    } else { $why += "VM $vm was not described in $project/$zone" }
  } catch { $why += "VM describe failed: $($_.Exception.Message)" } }

  $heartbeatAt = $null; $heartbeatAgeSec = $null; $idleSec = $null
  if ($hb) {
    if ($hb.PSObject.Properties['at'] -and $hb.at) {
      # ConvertFrom-Json turns an ISO-8601 string into [DateTime] here (PowerShell 7); ToUniversalTime
      # makes the age independent of this machine's zone (the same cast the human `-Status` path uses).
      # TOLERANT (2026-12-01): a malformed `at` (a stamp, a truncated value) must not kill this READ
      # surface (`agentq-cloud -Status -Json`, the document Vitals reads) - it reads as "no heartbeat".
      $hbDt = $null
      try { $hbDt = [DateTime]$hb.at } catch { $hbDt = $null }
      if ($hbDt) {
        $heartbeatAt = $hbDt.ToUniversalTime().ToString('o')
        $heartbeatAgeSec = [int][math]::Round(([DateTime]::UtcNow - $hbDt.ToUniversalTime()).TotalSeconds)
      }
    }
    if ($hb.PSObject.Properties['idleSec'] -and $null -ne $hb.idleSec) { $idleSec = [int]$hb.idleSec }
  }

  # The VM tells the coarse truth (suspended/stopped); the heartbeat tells idle vs busy while it runs.
  # `suspending` may come from either side (the runner writes it before it calls instances.suspend).
  $hbState = if ($hb -and $hb.PSObject.Properties['state']) { [string]$hb.state } else { '' }
  $state = 'unknown'
  if ($vst -eq 'TERMINATED') { $state = 'stopped' }
  elseif ($vst -eq 'SUSPENDED') { $state = 'suspended' }
  elseif ($vst -eq 'SUSPENDING') { $state = 'suspending' }
  elseif ($hbState -in @('idle', 'busy', 'suspending')) { $state = $hbState }

  # Disk headroom (the runner publishes freeGB since 2026-12-17) and the group's nodes from the
  # autoscaler's per-stem state file - both are free reads here, and they are what an operator (or the
  # hub panel) needs to see a lane fill up BEFORE it fails.
  $freeGB = $null
  if ($hb -and $hb.PSObject.Properties['freeGB'] -and $null -ne $hb.freeGB) { $freeGB = [double]$hb.freeGB }
  $groupNodes = @()
  try {
    $sf = Join-Path $Root ('autoscale/' + [regex]::Replace($ws, '-(?:b)?\d+$', '') + '.json')
    if (Test-Path -LiteralPath $sf) {
      $sd = Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json
      if ($sd.nodes) { $groupNodes = @($sd.nodes | ForEach-Object { [ordered]@{ name = $_.name; state = $_.state; busy = $_.busy; freeGB = $_.freeGB } }) }
    }
  } catch {}
  $row = [ordered]@{ ws = $ws; vm = $vm; project = $project; zone = $zone; state = $state; machineType = $vmt
    heartbeatAt = $heartbeatAt; heartbeatAgeSec = $heartbeatAgeSec; idleSec = $idleSec; queueDepth = (Get-DevcloudQueueDepth $ws)
    freeGB = $freeGB; groupNodes = $groupNodes; provider = $provider }
  [pscustomobject]@{ row = $row; why = @($why) }
}
function Get-DevcloudStatusDoc {
  $doc = [ordered]@{ v = 1; at = [DateTime]::UtcNow.ToString('o'); workspaces = @(); unavailable = @() }
  foreach ($name in @($Registry.Keys | Sort-Object)) {
    $r = Get-DevcloudWorkspaceRow -ws $name -project $Registry[$name].project -zone $Registry[$name].zone -provider "$($Registry[$name]['provider'])" -size "$($Registry[$name]['size'])"
    $doc.workspaces += $r.row
    if (@($r.why).Count) { $doc.unavailable += [ordered]@{ ws = $name; why = (@($r.why) -join '; ') } }
  }
  $doc
}

if ($Status) {
  # `-Status -Json` is the read-only machine surface Vitals calls (ADR 0050): stdout is the JSON and
  # nothing else. The block below it is the human table `-Status` has always printed, unchanged.
  if ($Json) { Out-Line ((Get-DevcloudStatusDoc) | ConvertTo-Json -Depth 6); exit 0 }
  if ($Provider -eq 'azure') { Out-Line ("{0}  azure  subscription {1}  region {2}  group {3}  (ephemeral: it deletes itself when idle)" -f $Vm, $Project, $Zone, $Registry[$Ws]['resourceGroup']) }
  else { & gcloud compute instances describe $Vm --project $Project --zone $Zone --format='table(name,status,machineType.basename(),lastStartTimestamp,lastSuspendedTimestamp)' 2>&1 | ForEach-Object { Out-Line "$_" } }
  $fix = if ($Provider -eq 'azure') { 'an Azure node is not reset: the autoscaler janitor deletes a dead one' } else { "gcloud compute instances reset $Vm --zone $Zone --project $Project" }
  $hbRaw = Read-Gcs "$Bucket/ws/$Ws/heartbeat"
  Out-Line "heartbeat: $hbRaw".TrimEnd()
  # The one-line diagnosis this cost an hour to reach by hand: RUNNING + a heartbeat that stopped moving
  # means the agent is wedged, not idle, and the queue will never be read.
  try {
    $hb = $hbRaw | ConvertFrom-Json
    $vst = Get-VmStatus
    if ($hb.PSObject.Properties['at'] -and $vst -eq 'RUNNING') {
      # ConvertFrom-Json turns an ISO-8601 string into [DateTime] here (PowerShell 7), so cast rather
      # than re-stringifying: "$($hb.at)" would be formatted for the local culture and fail to parse.
      $hbAge = [math]::Round(([DateTime]::UtcNow - ([DateTime]$hb.at).ToUniversalTime()).TotalSeconds)
      # 30 s is the heartbeat cadence and 300 s is ten missed beats: below that the agent may just be
      # between ticks, so the middle band reports what it sees instead of advising a reset.
      if ($hbAge -gt 300) { Out-Line "agent: STALE ${hbAge}s (heartbeat state '$($hb.state)') - reset it: $fix" }
      elseif ($hbAge -gt 90) { Out-Line "agent: quiet ${hbAge}s (heartbeat state '$($hb.state)'; it beats every 30 s) - read again in a minute, then: $fix" }
      else { Out-Line "agent: ok (${hbAge}s ago, state '$($hb.state)')" }
    } elseif ($vst -ne 'RUNNING') { Out-Line "agent: n/a ($Vm is $vst)" }
  } catch { Out-Line "agent: unknown ($($_.Exception.Message))" }
  & gcloud storage ls "$Bucket/ws/$Ws/queue/" 2>$null | ForEach-Object { Out-Line "queued: $_" }
  exit 0
}
if ($Suspend) { if ($Provider -eq 'azure') { [Console]::Error.WriteLine("agentq-cloud: $Vm is an Azure node - never suspended, it deletes itself when idle"); exit 2 }; Invoke-VmOp suspend; Out-Line "suspend requested for $Vm"; exit 0 }
if ($IdleSuspend) { if ($Provider -eq 'azure') { Out-Line "no suspend: $Vm is an Azure node (it deletes itself when idle)"; exit 0 }; $null = Invoke-IdleSuspend "$(Get-VmStatus)"; exit 0 }
if ($Prewake) {
  # Wake the workspace and RETURN. No job, no queue entry: the caller wanted a running VM, not a run.
  # The op is chosen by the pure Get-PrewakeAction; a transient state is polled (no op) until it settles.
  $from = Get-VmStatus
  # An Azure node has nothing to wake: RUNNING is 'none', a booting one is polled ('wait'), a deleting one is gone.
  if ($Provider -eq 'azure' -and $from -eq 'DELETING') { [Console]::Error.WriteLine("agentq-cloud: $Vm (Azure) deleted itself - nothing to wake"); exit 4 }
  $action = Get-PrewakeAction -Status $from
  $latencyS = 0.0
  if ($action -eq 'resume') { Invoke-VmOp resume }
  elseif ($action -eq 'start') { Invoke-VmOp start }
  if ($action -ne 'none') {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $PrewakeWaitSec) {
      Start-Sleep -Seconds 5
      if ((Get-VmStatus) -eq 'RUNNING') { $latencyS = [math]::Round($sw.Elapsed.TotalSeconds, 1); break }
    }
    if ($latencyS -eq 0.0) {
      if ($Json) { Out-Line (([ordered]@{ ws = $Ws; vm = $Vm; from = $from; action = $action; to = 'timeout'; latencyS = $null }) | ConvertTo-Json -Compress) }
      [Console]::Error.WriteLine("agentq-cloud: $Vm did not reach RUNNING within ${PrewakeWaitSec}s (was $from, action $action)")
      exit 4
    }
  }
  if ($Json) { Out-Line (([ordered]@{ ws = $Ws; vm = $Vm; from = $from; action = $action; to = 'RUNNING'; latencyS = $latencyS }) | ConvertTo-Json -Compress) }
  elseif ($action -eq 'none') { Out-Line "[agentq-cloud] $Vm already RUNNING (nothing to do)" }
  else { Out-Line ("[agentq-cloud] {0} {1} -> RUNNING after {2:N1}s (prewake)" -f $Vm, $action, $latencyS) }
  Write-Journal @{ event = 'cloud-prewake'; resource = "cloud:$Ws"; ws = $Ws; from = $from; action = $action; latencyS = $latencyS }
  exit 0
}
if (-not $Rest.Count) { [Console]::Error.WriteLine('agentq-cloud: no command (put it after --)'); exit 2 }
if (-not $Purpose -or $Purpose.Length -lt 3) { [Console]::Error.WriteLine('agentq-cloud: -Purpose is required'); exit 2 }

# ---- delta decision (pure: ps/tests/test-agentq-cloud.ps1 drives these directly) ------------------
# A clean working tree makes the delta patch PROVABLY empty - `read-tree HEAD; add -A; diff` can only
# produce nothing when `git status --porcelain` says nothing - so building it is pure waste. Measured
# on the proposal's repo (18 671 tracked files): 3.59 s clean vs 4.02-4.62 s with one file dirty, and
# there are five submissions per land. This is the GENERAL form of the -NoPatch the codai gate wrapper
# passes: the property belongs here, for every repo, not in each repo's gate wrapper.
function Test-PorcelainClean {
  # Pure: is `git status --porcelain` output empty? That is the SSOT for "the working tree has nothing
  # to send": untracked files appear as `??`, so an untracked-only tree is NOT clean (the temp-index
  # build would capture them). A whitespace-only line counts as nothing - git emits none, but a captured
  # stream can carry a trailing blank, and a blank is never a change.
  param([string[]]$Lines)
  return (@($Lines | Where-Object { "$_".Trim() }).Count -eq 0)
}
function Get-PatchDecision {
  # Pure: whether to BUILD the working-tree delta patch. Two independent reasons to skip, each NAMED so
  # the caller can say which fired: `nopatch` (the explicit flag, unchanged) and `clean-tree` (the
  # porcelain is empty, so the build can only produce an empty patch). `dirty-tree` is the one case that
  # builds. Kept pure so both the new branch and the old one are provable offline, without a cloud run.
  param([bool]$NoPatch = $false, [bool]$RepoClean = $false)
  if ($NoPatch) { return @{ build = $false; reason = 'nopatch' } }
  if ($RepoClean) { return @{ build = $false; reason = 'clean-tree' } }
  return @{ build = $true; reason = 'dirty-tree' }
}

function Test-StaleBundleBase {
  # Pure: does this FAILED run prove the workspace advertised a bundle base it could not apply?
  # True only when a THIN bundle was sent (a full one has no base to blame), the run actually FAILED, this
  # run did not already force a full bundle - that is what bounds the retry to ONE attempt - and the log
  # carries the runner's own words. Those strings are the runner's (`git fetch` stderr and its own
  # sentence), not a paraphrase: a match means the sync step really refused the bundle. A command's failure
  # cannot produce them, because the sync step runs BEFORE the command ever starts.
  param([int]$ExitCode, [string]$Log, [bool]$HadThinBundle, [bool]$AlreadyFull = $false)
  if ($AlreadyFull) { return $false }
  if ($ExitCode -eq 0) { return $false }
  if (-not $HadThinBundle) { return $false }
  $t = "$Log"
  return ($t.Contains('lacks these prerequisite commits') -or $t.Contains('bundle fetch failed'))
}

function Repair-StaleBundleClaim {
  # Best effort, NEVER fatal. Drop ONE sha from the workspace's bundle-base claim - the one this run just
  # proved unapplicable - so the next client of this repo does not pick it and pay the same failed job.
  # The object is re-read immediately before the write to shrink the window against the runner's own
  # publishKnown (which writes the same object after every job). Losing that race can only resurrect an
  # older sha, and a SHORTER claim can only ever make a client ship a BIGGER bundle, so this cannot turn a
  # working job into a failing one - the same direction the runner's own healKnownClaims relies on.
  param([string]$Ws, [string]$Repo, [string]$Bucket, [string]$BadSha)
  try {
    if (-not $BadSha) { return $false }
    $name = "ws/$Ws/repos/$Repo.json"
    $raw = Read-Gcs "$Bucket/$name"
    if (-not $raw) { return $false }
    $doc = $raw | ConvertFrom-Json
    if (-not $doc.PSObject.Properties['shas']) { return $false }
    $shas = @($doc.shas)
    if ($shas -notcontains $BadSha) { return $false }
    $keep = @($shas | Where-Object { "$_" -ne $BadSha })
    $host0 = ''
    if ($doc.PSObject.Properties['host']) { $host0 = "$($doc.host)" }
    $body = @{ repo = $Repo; shas = $keep; at = [DateTime]::UtcNow.ToString('o'); host = $host0; dropped = $BadSha } | ConvertTo-Json -Compress
    $f = Join-Path ([IO.Path]::GetTempPath()) ("agentq-claim-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
    [IO.File]::WriteAllText($f, $body, (New-Object System.Text.UTF8Encoding($false)))
    try { Write-Obj $name $f 'application/json' } finally { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue }
    return $true
  } catch { return $false }
}

# ---- repo + delta ---------------------------------------------------------------------------
$repoDir = if ($RepoArg) { $RepoArg } else { (Get-Location).Path }
$top = (& git -C $repoDir rev-parse --show-toplevel 2>$null); if (-not $top) { [Console]::Error.WriteLine("agentq-cloud: $repoDir is not a git repo"); exit 2 }
$top = $top -replace '/', '\'
$common = (& git -C $top rev-parse --path-format=absolute --git-common-dir)
$repoName = (Split-Path (Split-Path $common -Parent) -Leaf).ToLowerInvariant()
$head = (& git -C $top rev-parse HEAD).Trim()
$id = '{0}-{1}' -f [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 6))
$tmp = Join-Path ([IO.Path]::GetTempPath()) "agentq-cloud-$id"; New-Item -ItemType Directory -Force $tmp | Out-Null
$cmd = ($Rest | ForEach-Object { $s = "$_"; if ($s -match '^[\w@./:=,+-]+$') { $s } else { "'" + ($s -replace "'", "'\''") + "'" } }) -join ' '
$t0 = [DateTime]::UtcNow
$prevEap = $ErrorActionPreference
$submitted = $false
# Circuit breaker (2026-10-17): ws-codai was deleted and every hook paid ~5 s of gcloud plus a
# failed commit before anyone noticed. A failure before the queue entry exists records
# cloud-down/<ws>.json; agentq reads it and places runs locally until it expires.
$DownDir = Join-Path $Root 'cloud-down'; $DownFile = Join-Path $DownDir "$Ws.json"
$DownMin = if ($env:AGENTQ_CLOUD_DOWN_MIN) { [int]$env:AGENTQ_CLOUD_DOWN_MIN } else { 15 }
try {
  # 1. resume first (runs in parallel with delta building). OFF (default): await it here, exactly as
  #    before. ON (-AsyncResume): FILE it and let the bundle/patch/upload proceed while the VM warms; the
  #    handle is awaited once, at the queue point (Wait-VmWake), so the wake is off the pre-upload path.
  $st = Get-VmStatus; $resumeFrom = $st; $resumeAt = $null; $wake = $null
  # An Azure node is never woken: RUNNING takes the job, PROVISIONING (booting) queues it like a starting GCE
  # VM; anything else (it deleted itself, or died) is "unavailable, nothing submitted".
  if ($Provider -eq 'azure' -and $st -notin 'RUNNING', 'PROVISIONING') { throw "azure node $Vm is $st - an Azure node is never woken (it deleted itself or died)" }
  if ($st -eq 'SUSPENDED') {
    if ($AsyncResume) { $wake = Start-VmOpAsync resume; $resumeAt = [DateTime]::UtcNow; Out-Line "[agentq-cloud] resuming $Vm (was SUSPENDED) - filed async, the delta builds while it warms" }
    else { Invoke-VmOp resume; $resumeAt = [DateTime]::UtcNow; Out-Line "[agentq-cloud] resuming $Vm (was SUSPENDED)" }
  }
  elseif ($st -eq 'TERMINATED') {
    if ($AsyncResume) { $wake = Start-VmOpAsync start; $resumeAt = [DateTime]::UtcNow; Out-Line "[agentq-cloud] starting $Vm (was TERMINATED) - filed async, the delta builds while it warms" }
    else { Invoke-VmOp start; $resumeAt = [DateTime]::UtcNow; Out-Line "[agentq-cloud] starting $Vm (was TERMINATED)" }
  }
  elseif ($st -eq 'SUSPENDING') { Out-Line "[agentq-cloud] $Vm is SUSPENDING; will resume when it settles" }

  # 2. bundle: newest known sha that is an ancestor of HEAD
  $known = @()
  if ($FullBundle) {
    Out-Line "[agentq-cloud] -FullBundle: ignoring the workspace's advertised shas, sending the whole history"
  } else {
    $kj = Read-Gcs "$Bucket/ws/$Ws/repos/$repoName.json"
    if ($kj) { try { $known = @(($kj | ConvertFrom-Json).shas) } catch {} }
  }
  $base = $null
  foreach ($k in $known) { & git -C $top merge-base --is-ancestor $k $head 2>$null; if ($LASTEXITCODE -eq 0) { $base = $k; break } }
  $hasBundle = $base -ne $head
  if ($hasBundle) {
    $bf = Join-Path $tmp 'bundle'
    $ErrorActionPreference = 'Continue'
    if ($base) { & git -C $top bundle create -q $bf HEAD "^$base" 2>&1 | Out-Null } else { & git -C $top bundle create -q $bf HEAD 2>&1 | Out-Null }
    $rc = $LASTEXITCODE; $ErrorActionPreference = $prevEap
    if ($rc) { throw "git bundle create failed (rc $rc)" }
    # The bundle must be named HEAD (every runner fetches `HEAD:refs/devcloud/in/<id>`), so it is built from
    # the live HEAD - which a commit or an autosync may have moved since $head was read. Prove it carries
    # $head: its HEAD is $head, or a descendant of it (then $head's commits travel too and the job still
    # runs on exactly $head). A HEAD moved sideways would ship commits the spec does not name: refuse to
    # submit (nothing is uploaded yet), rather than queue a job whose parts disagree.
    $ErrorActionPreference = 'Continue'
    $bundleHead = "$(@(& git -C $top bundle list-heads $bf 2>$null) | Where-Object { "$_" -match '\sHEAD$' } | Select-Object -First 1)".Split(' ')[0].Trim()
    $ErrorActionPreference = $prevEap
    if (-not $bundleHead) { throw "the bundle names no HEAD (git bundle list-heads $bf) - nothing submitted" }
    if ($bundleHead -ne $head) {
      & git -C $top merge-base --is-ancestor $head $bundleHead 2>$null
      if ($LASTEXITCODE -ne 0) { throw "HEAD moved from $head to $bundleHead (not a descendant) while the job was being built - nothing submitted" }
      Out-Line "[agentq-cloud] HEAD moved to $($bundleHead.Substring(0,9)) during the submit; the bundle carries it, the job runs on $($head.Substring(0,9)) as read"
    }
    Out-Line ("[agentq-cloud] bundle {0} ({1:N1} MB, base {2})" -f $(if ($base) { "$($base.Substring(0,9))..$($head.Substring(0,9))" } else { "full $($head.Substring(0,9))" }), ((Get-Item $bf).Length / 1MB), $(if ($base) { 'known' } else { 'none' }))
  } else { Out-Line "[agentq-cloud] workspace already has $($head.Substring(0,9)), no bundle" }

  # 3. patch: working tree vs $head incl. untracked, in a temp index (shared index untouched).
  #    The build is SKIPPED when the tree is provably clean: `git status --porcelain` empty means
  #    read-tree/add/diff can only produce an empty patch (see Get-PatchDecision). The porcelain read
  #    is one `git status` instead of a full add -A pass, and `--no-optional-locks` keeps it off the
  #    shared index (no refresh write) - the same guarantee the build's own temp index gives. A git
  #    error lands on stderr and reads as NOT clean, so the fail-safe direction is always to build.
  #    The SAME temp index then gives expectTree (write-tree): exactly $head + this patch.
  $hasPatch = $false
  $expectTree = ''
  $porcelain = @()
  if (-not $NoPatch) {
    $ErrorActionPreference = 'Continue'
    $porcelain = @(& git --no-optional-locks -C $top status --porcelain 2>&1)
    $ErrorActionPreference = $prevEap
  }
  $patchDec = Get-PatchDecision -NoPatch $NoPatch -RepoClean (Test-PorcelainClean $porcelain)
  if ($patchDec.build) {
    $pf = Join-Path $tmp 'patch'; $ix = Join-Path $tmp 'index'
    $oldIx = $env:GIT_INDEX_FILE; $env:GIT_INDEX_FILE = $ix
    $ErrorActionPreference = 'Continue'
    try {
      # seed from the real index (read only, copied): its stat cache makes `add -A` 5x faster;
      # read-tree $head then resets the entries so staged-vs-unstaged does not matter.
      $realIx = Join-Path ((& git -C $top rev-parse --absolute-git-dir) -replace '/', '\') 'index'
      if (Test-Path -LiteralPath $realIx) { [IO.File]::Copy($realIx, $ix, $true) }
      & git -C $top read-tree $head 2>&1 | Out-Null
      & git -C $top add -A 2>&1 | Out-Null
      & git -C $top diff --cached --binary --no-color --no-ext-diff --output=$pf $head 2>&1 | Out-Null
      $rc = $LASTEXITCODE
      # Never fatal: without it the runner still verifies the sha and the delta digest.
      if (-not $rc) { $expectTree = "$(& git -C $top write-tree 2>$null)".Trim(); if ($LASTEXITCODE) { $expectTree = '' } }
    } finally { $ErrorActionPreference = $prevEap; if ($null -ne $oldIx) { $env:GIT_INDEX_FILE = $oldIx } else { Remove-Item Env:GIT_INDEX_FILE -ErrorAction SilentlyContinue } }
    if ($rc) { throw "git diff for the patch failed (rc $rc)" }
    $hasPatch = (Test-Path $pf) -and (Get-Item $pf).Length -gt 0
    Out-Line ("[agentq-cloud] patch {0}" -f $(if ($hasPatch) { '{0:N1} KB' -f ((Get-Item $pf).Length / 1KB) } else { 'none (clean tree)' }))
  } elseif ($patchDec.reason -eq 'clean-tree') {
    # ONE line, the same `[agentq-cloud] patch ...` shape other agents and docs parse. `nopatch` prints
    # nothing, exactly as before - the explicit flag has always meant "the caller already knows".
    Out-Line "[agentq-cloud] patch none (clean tree; git status --porcelain empty, build skipped)"
  }
  # No patch travels (clean tree, -NoPatch, or an empty diff): the runner must see exactly $head's tree.
  if (-not $hasPatch) { $ErrorActionPreference = 'Continue'; $expectTree = "$(& git -C $top rev-parse "$head^{tree}" 2>$null)".Trim(); if ($LASTEXITCODE) { $expectTree = '' }; $ErrorActionPreference = $prevEap }
  $deltaDigest = Get-CloudDeltaDigest $(if ($hasPatch) { $pf } else { '' })

  # 4. upload artefacts, then the queue entry LAST (the agent may claim it the moment it lands)
  if ($hasBundle) { Write-Obj "jobs/$id/bundle" (Join-Path $tmp 'bundle') }
  if ($hasPatch) { Write-Obj "jobs/$id/patch" (Join-Path $tmp 'patch') }
  # argv: Windows workspaces quote for PowerShell from the raw tokens (cmd is POSIX-quoted for bash).
  # v2 = v1 + deltaDigest/expectTree, which a v2 runner enforces (spec/job.md); a runner that predates v2
  # never reads `v` and runs it as before, reporting a result without sha (accepted as unattributed).
  $spec = [ordered]@{ v = 2; id = $id; repo = $repoName; sha = $head; bundle = $hasBundle; patch = $hasPatch; cmd = $cmd; argv = @($Rest | ForEach-Object { "$_" })
    timeoutSec = $TimeoutMin * 60; lane = $Lane; purpose = $Purpose; session = $Session; noInstall = $NoInstall
    submittedAt = [DateTime]::UtcNow.ToString('o'); client = $env:COMPUTERNAME; deltaDigest = $deltaDigest }
  if ($expectTree -match '^[0-9a-f]{40}([0-9a-f]{24})?$') { $spec.expectTree = $expectTree } else { Out-Line '[agentq-cloud] expectTree not computed - the runner verifies the sha and the delta digest only' }
  $sf = Join-Path $tmp 'spec.json'; [IO.File]::WriteAllText($sf, ($spec | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
  # Rolling-24h budget guard: refuse to submit once the window is at the cap. Nothing the workspace would
  # ACT on has landed yet (the queue entry below is the acceptance point), so exit 4 = nothing submitted.
  if (Test-CloudBudgetExceeded) {
    $spent = [math]::Round((Get-CloudSpend24h), 2); $cap = [math]::Round((Get-CloudBudgetEur), 2)
    [Console]::Error.WriteLine("agentq-cloud: rolling-24h budget for $CtlProject reached ($spent / $cap EUR, DEVCLOUD_PROJECT_BUDGET_EUR) - nothing submitted")
    Write-Journal @{ event = 'cloud-budget-block'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; kind = 'cloud'; spentEur = $spent; capEur = $cap }
    exit 4
  }
  # The acceptance point: with an async wake in flight, confirm the VM can actually take the job before
  # the queue entry lands. $wake is $null when OFF (or a SUSPENDING VM), so the default path is untouched.
  if ($wake) { Wait-VmWake -wake $wake -TimeoutSec $AsyncResumeWaitSec }
  Write-Obj "ws/$Ws/queue/$id.json" $sf 'application/json'
  $submitted = $true
  Add-CloudSpend $Ws $CostEur
  # The workspace is settled now, so the job record can say where this really ran. Only the record of
  # the job that owns this child is touched; a caller that did not come from job-start has no id here.
  if ($env:AGENTQ_JOB_ID) { Update-Job "$($env:AGENTQ_JOB_ID)" @{ placement = "cloud:$Ws" } }
  Remove-Item -LiteralPath $DownFile -ErrorAction SilentlyContinue
  $queuedAt = [DateTime]::UtcNow
  $submitSec = [math]::Round(([DateTime]::UtcNow - $t0).TotalSeconds, 1)
  Write-Journal @{ event = 'cloud-queued'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; command = $cmd; sha = $head; submitSec = $submitSec; specV = 2; deltaDigest = $deltaDigest; expectTree = $expectTree }
  Out-Line "[agentq-cloud] queued $id on $Vm ($Project/$Zone) in ${submitSec}s: $cmd"

  # ---- elastic lanes (2026-12-17): keep capacity >= demand, WITHOUT blocking this caller ------------
  # The job is QUEUED. A runner on another node of the same group (ws-<stem>-<n>) can claim it only if
  # such a node exists, so ask the autoscaler - DETACHED, cooldown-guarded inside the tool - to wake or
  # create one. It also refreshes the loadmap placement reads, so the NEXT submit lands on the least
  # loaded node instead of hashing onto this one. Silent by design: capacity is best-effort, the queued
  # job is not.
  try {
    $az = Join-Path $PSScriptRoot 'devcloud-autoscale.ps1'
    $cfgAz = Get-Variable -Name cfgObj -ValueOnly -ErrorAction SilentlyContinue
    $azOn = $true
    if ($cfgAz -and $cfgAz.PSObject.Properties['cloudAutoscale'] -and $cfgAz.cloudAutoscale.PSObject.Properties['enabled']) { $azOn = [bool]$cfgAz.cloudAutoscale.enabled }
    if ($azOn -and (Test-Path -LiteralPath $az)) {
      Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', ('"{0}"' -f $az), '-Ws', $Ws, '-Demand', '-Apply', '-Quiet') -WindowStyle Hidden | Out-Null
    }
  } catch {}

  # 5. a SUSPENDING vm cannot be resumed until it is SUSPENDED
  if ($st -eq 'SUSPENDING') {
    $until = [DateTime]::UtcNow.AddMinutes(5)
    while ((Get-VmStatus) -eq 'SUSPENDING' -and [DateTime]::UtcNow -lt $until) { Start-Sleep 5 }
    if ((Get-VmStatus) -eq 'SUSPENDED') { Invoke-VmOp resume; $resumeAt = [DateTime]::UtcNow; Out-Line "[agentq-cloud] resuming $Vm" }
  }

  # 6. stream the log until result.json exists
  $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMin + 15)
  $hardDeadline = $queuedAt.AddMinutes($TimeoutMin + 135)   # a ceiling on every deadline extension below
  $printed = 0; $claimedAt = $null; $runningAt = $null; $result = $null
  # Liveness. A supervisor (run-build.ps1's wedge watchdog, a land, a CI step) judges "no output AND no
  # child CPU" as wedged, and waiting for a remote job is exactly that shape: this process is alive and
  # blocked on GCS polls while the runner on the VM prints nothing for tens of minutes. 2026-11-28: an
  # 86-minute silent wait held the cap-1 verify:agentq resource and blocked every land behind it. Emit a
  # heartbeat so the silence is never mistaken for a hang; 0 disables it (AGENTQ_CLOUD_BEAT_SEC).
  $beatSec = if ($env:AGENTQ_CLOUD_BEAT_SEC) { [double]$env:AGENTQ_CLOUD_BEAT_SEC } else { 150 }
  $lastBeat = [DateTime]::UtcNow
  $lastLogAt = [DateTime]::UtcNow
  # Bound the remote silence (see Get-CloudStallAbortReason): a wedged run must not hold the shared gate
  # resource for the whole timeout. Config agentqCloudStallAbortSec / env AGENTQ_CLOUD_STALL_ABORT_SEC.
  $stallAbortSec = 900
  if ("$($env:AGENTQ_CLOUD_STALL_ABORT_SEC)" -match '^\d+$') { $stallAbortSec = [int]$env:AGENTQ_CLOUD_STALL_ABORT_SEC }
  $cfgO = Get-Variable -Name cfgObj -ValueOnly -ErrorAction SilentlyContinue
  if ($cfgO -and $cfgO.PSObject.Properties['agentqCloudStallAbortSec']) { $sv = $cfgO.PSObject.Properties['agentqCloudStallAbortSec'].Value; if ("$sv" -match '^\d+$') { $stallAbortSec = [int]$sv } }
  $stallReason = ''
  # Repeated, BOUNDED, backed-off heal. The old one-shot $healedAt guard meant a SECOND failure was never
  # healed and the run died at the deadline with "no result before deadline" (38 in the journal). Each
  # attempt is (a) taken only when the workspace is stale, idle AND no peer job is in flight, (b) counted,
  # and (c) paced by a doubling backoff. The cursor is reset after every EVALUATED attempt (heal or skip),
  # so the evidence is read at most once per interval rather than on every 1.5 s tick.
  $HealMax = 3
  $healCount = 0
  $healCursor = $queuedAt
  $skippedPeers = @{}
  # The base of the heal backoff: short only when THIS run woke the VM ($resumeAt is set by a resume/start
  # in this run), because then a heartbeat that predates our own queue is proof of a frozen runner rather
  # than an unknown peer's long job. A VM that was already RUNNING keeps the conservative StaleClaimMin.
  $healFirstMin = Get-HealFirstIntervalMin -Resumed ([bool]$resumeAt) -WakeFirstHealMin $WakeFirstHealMin -StaleClaimMin $StaleClaimMin
  :wait while ([DateTime]::UtcNow -lt $deadline) {
    if ($resumeAt -and -not $runningAt) { if ((Get-VmStatus) -eq 'RUNNING') { $runningAt = [DateTime]::UtcNow; Out-Line ("[agentq-cloud] {0} RUNNING after {1:N0}s" -f $Vm, ($runningAt - $resumeAt).TotalSeconds) } }
    if (-not $claimedAt) { if (Read-Gcs "$Bucket/jobs/$id/claimed") { $claimedAt = [DateTime]::UtcNow } }
    # Cheap pre-filter: no evidence is read (no GCS, no compute) until this attempt's backoff has elapsed.
    $sinceCursor = ([DateTime]::UtcNow - $healCursor).TotalMinutes
    if (-not $claimedAt -and -not $NoHeal -and $healCount -lt $HealMax -and $sinceCursor -ge (Get-HealBackoffMin -HealsDone $healCount -FirstMin $healFirstMin)) {
      $sinceQueue = ([DateTime]::UtcNow - $queuedAt).TotalMinutes
      $hbAt = $null
      try { $hb = (Read-Gcs "$Bucket/ws/$Ws/heartbeat") | ConvertFrom-Json; if ($hb.PSObject.Properties['at']) { $hbAt = ([DateTime]$hb.at).ToUniversalTime() } } catch { $hbAt = $null }
      $hbAge = if ($hbAt) { [math]::Round(([DateTime]::UtcNow - $hbAt).TotalSeconds) } else { $null }
      # Older than the submission is the precise test; silent for the whole wait is the same thing seen
      # from the workspace's clock, so the OR survives a skew between it and this machine.
      # ws/<ws>/busy is written by the runner while it runs ANY job; honour it before touching the VM.
      $busyRaw = $null
      try { $busyRaw = Read-Gcs "$Bucket/ws/$Ws/busy" } catch { $busyRaw = $null }
      $peerBusy = Test-CloudPeerBusy -Marker $busyRaw -SelfJobId $id -Now ([DateTime]::UtcNow)
      $dec = Get-CloudHealDecision -NoHeal $false -Claimed $false -HealCount $healCount -HealMax $HealMax `
        -SinceCursorMin $sinceCursor -FirstIntervalMin $StaleClaimMin `
        -HeartbeatAgeSec $hbAge -HeartbeatOlderThanQueue ([bool]($hbAt -and $hbAt -lt $queuedAt)) -PeerBusy $peerBusy
      $healCursor = [DateTime]::UtcNow   # an evaluated attempt: the next one waits a full backoff
      switch ($dec.action) {
        'act' {
          $vst = Get-VmStatus
          # An Azure node is never reset or resumed. Stale, unclaimed and no peer = it is dead (it deleted itself or
          # its VM died): end the wait now - the spec is marked abandoned below - instead of at the deadline.
          if ($Provider -eq 'azure' -and $vst -notin 'RUNNING', 'PROVISIONING') { $stallReason = "azure node $Vm is $vst and never claimed the job (an Azure node is not healed; the autoscaler replaces it)"; Out-Line ("[agentq-cloud] ABORTING the wait for {0}: {1}" -f $id, $stallReason); break wait }
          $act = if ($Provider -eq 'azure') { $null } elseif ($vst -eq 'RUNNING') { 'reset' } elseif ($vst -eq 'SUSPENDED') { 'resume' } else { $null }
          if ($act) {
            Invoke-VmOp $act
            $healCount++
            Out-Line ("[agentq-cloud] unclaimed after {0:N0} min and the heartbeat is {1}s old ($Vm $vst) - heal #{2}/{3}: {4} {5}, waiting" -f $sinceQueue, $hbAge, $healCount, $HealMax, $act, $Vm)
            Write-Journal @{ event = 'cloud-heal'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; attempt = $healCount; maxAttempts = $HealMax; vmState = $vst; heartbeatAgeSec = $hbAge; action = $act }
          } else { Out-Line ("[agentq-cloud] unclaimed after {0:N0} min and the heartbeat is {1}s old but $Vm is $vst - leaving it alone" -f $sinceQueue, $hbAge) }
        }
        'skip-peer' {
          # NEVER reset a workspace a peer is running on. Journal once per peer job and keep waiting; the
          # peer marker carries its own deadline, so this clears itself when that run's timeout passes.
          $peerJob = ''
          if ($busyRaw) { try { $bp = $busyRaw | ConvertFrom-Json; if ($bp.PSObject.Properties['job']) { $peerJob = "$($bp.job)" } } catch {} }
          $peerKey = if ($peerJob) { $peerJob } else { 'unknown' }
          if (-not $skippedPeers.ContainsKey($peerKey)) {
            $skippedPeers[$peerKey] = [DateTime]::UtcNow
            Out-Line ("[agentq-cloud] unclaimed after {0:N0} min but another job ({1}) is in flight on $Vm - NOT resetting, waiting" -f $sinceQueue, $peerKey)
            Write-Journal @{ event = 'cloud-heal-skipped'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; peerJob = $peerKey; heartbeatAgeSec = $hbAge; reason = 'peer job in flight' }
          }
        }
      }
      # Extend the deadline so this attempt's next backoff (plus one stale window) can be reached, instead
      # of the old flat +10 min - bounded by $hardDeadline so a stuck run still ends on its own.
      $want = [DateTime]::UtcNow.AddMinutes((Get-HealBackoffMin -HealsDone $healCount -FirstMin $StaleClaimMin) + $StaleClaimMin)
      if ($want -gt $hardDeadline) { $want = $hardDeadline }
      if ($deadline -lt $want) { $deadline = $want }
    }
    $logTxt = Read-Gcs "$Bucket/jobs/$id/log"
    if ($logTxt -and $logTxt.Length -gt $printed) { [Console]::Out.Write($logTxt.Substring($printed)); $printed = $logTxt.Length; $lastLogAt = [DateTime]::UtcNow; if (-not $claimedAt) { $claimedAt = [DateTime]::UtcNow } }
    $r = Read-Gcs "$Bucket/jobs/$id/result.json"
    if ($r) {
      $result = $r | ConvertFrom-Json
      $logTxt = Read-Gcs "$Bucket/jobs/$id/log"; if ($logTxt -and $logTxt.Length -gt $printed) { [Console]::Out.Write($logTxt.Substring($printed)) }
      break
    }
    if ($stallAbortSec -gt 0) {
      $quietNow = [int][math]::Round(([DateTime]::UtcNow - $lastLogAt).TotalSeconds)
      $why = Get-CloudStallAbortReason -QuietSec $quietNow -Streamed ([bool]($printed -gt 0)) -WaitedMin (([DateTime]::UtcNow - $queuedAt).TotalMinutes) -AbortSec $stallAbortSec
      if ($why) { $stallReason = $why; Out-Line ("[agentq-cloud] ABORTING the wait for {0}: {1}" -f $id, $why); break }
    }    if ($beatSec -gt 0 -and ([DateTime]::UtcNow - $lastBeat).TotalSeconds -ge $beatSec) {
      $lastBeat = [DateTime]::UtcNow
      $waitMin = [math]::Round(([DateTime]::UtcNow - $queuedAt).TotalMinutes, 1)
      $quietSec = [int][math]::Round(([DateTime]::UtcNow - $lastLogAt).TotalSeconds)
      Out-Line (Get-CloudBeatLine -JobId $id -WaitMin $waitMin -QuietSec $quietSec -PrintedKB ($printed / 1KB) -DeadlineUtc $deadline.ToUniversalTime())
    }
    Start-Sleep -Milliseconds 1500
  }
  $end = [DateTime]::UtcNow
  if (-not $result) {
    $failReason = if ($stallReason) { "the run stopped logging and the WAIT WAS ABORTED to free the shared gate resource - $stallReason" } else { 'no result before the deadline - the run never reported back, so this is the machine or the network, not the command' }
    Write-Journal @{ event = 'cloud-fail'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; stalled = [bool]$stallReason; reason = $failReason; holdSec = [math]::Round(($end - $t0).TotalSeconds, 1); waitSec = 0 }
    # A run with no result still owes the repo its evidence: whatever log had been streamed, so a wedged
    # run is a dated artefact rather than a story (exit 3 = timed out waiting after submit).
    try {
      $ev = Save-CloudEvidence -RepoDir $top -JobId $id -Log $logTxt -ExitCode 3 -TotalSec (($end - $t0).TotalSeconds) -Purpose $Purpose -Lane $Lane -Region "$Vm, $Project $Zone" -Command $cmd
      Out-Line ("[agentq-cloud] evidence {0} ({1} bytes) -> {2}" -f $ev.logRelative, $ev.logBytes, $(if ($ev.journalAdded) { "$($ev.journalPath) (row appended)" } else { $ev.journalSkipped }))
    } catch { [Console]::Error.WriteLine("agentq-cloud: evidence not written ($($_.Exception.Message))") }
    # RETIRE the queue entry (2026-12-03). The runner deletes a spec the instant it CLAIMS it, so an
    # unclaimed entry survives indefinitely: the next VM to boot picks it up and runs a job whose client
    # has already given up - on a stale sha, and contradicting the "no result" row this client just wrote
    # into the repo's ledger (measured: job 20261126-081241-fda408 was left exactly like this, and its
    # absence from the bucket is indistinguishable from a job that never existed).
    # MARKING, not deleting: an object delete is irreversible, this is a shared bucket, and the runner
    # already has the delete-on-claim path that retires the entry. A failure here must never mask the
    # real one, so it is reported and swallowed.
    try {
      if (Test-Path -LiteralPath $sf) {
        $marked = Get-Content -LiteralPath $sf -Raw | ConvertFrom-Json
        $marked | Add-Member -NotePropertyName 'abandonedAt' -NotePropertyValue ([DateTime]::UtcNow.ToString('o')) -Force
        $mf = Join-Path $tmp 'spec-abandoned.json'
        [IO.File]::WriteAllText($mf, ($marked | ConvertTo-Json -Compress), (New-Object -TypeName System.Text.UTF8Encoding -ArgumentList $false))
        Write-Obj "ws/$Ws/queue/$id.json" $mf 'application/json'
        Write-Journal @{ event = 'cloud-abandoned'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; reason = 'the client gave up before any runner claimed it; the spec is marked so a later runner retires it without running it' }
        Out-Line "[agentq-cloud] marked $id abandoned in the queue - a later runner retires it without running it"
      }
    } catch { [Console]::Error.WriteLine("agentq-cloud: could not mark $id abandoned ($($_.Exception.Message))") }
    [Console]::Error.WriteLine("agentq-cloud: no result for $id within $($TimeoutMin + 15) min (log: $Bucket/jobs/$id/log)"); exit 3
  }
  $claimRef = if ($claimedAt) { $claimedAt } else { $end }
  $waitSec = [math]::Round(($claimRef - $queuedAt).TotalSeconds, 1)
  $resumeSec = if ($resumeAt -and $runningAt) { [math]::Round(($runningAt - $resumeAt).TotalSeconds, 1) } else { $null }
  # ATTRIBUTION (spec v2): only a result that IS this submission's may decide the run. A stale or foreign
  # result.json - another id, another sha, another delta - is journalled and the run counts as FAILED (65,
  # not its exit: that exit belongs to some other work). The runner's own refusal reason is carried along.
  # Config cloudRequireAttribution: true | false | ["<ws>", ...] (default false until every runner is v2); env AGENTQ_CLOUD_REQUIRE_ATTRIBUTION=1.
  $requireAttribution = "$($env:AGENTQ_CLOUD_REQUIRE_ATTRIBUTION)" -match '^(?i)(1|true)$'
  $cfgA = Get-Variable -Name cfgObj -ValueOnly -ErrorAction SilentlyContinue
  if (-not $requireAttribution -and $cfgA -and $cfgA.PSObject.Properties['cloudRequireAttribution']) {
    $rv = $cfgA.PSObject.Properties['cloudRequireAttribution'].Value
    $requireAttribution = if ($rv -is [array]) { "$Ws" -in @($rv | ForEach-Object { "$_" }) } else { $rv -eq $true -or "$rv" -match '^(?i)(1|true)$' }
  }
  $att = Test-CloudResultAttribution -Result $result -JobId $id -Sha $head -DeltaDigest $deltaDigest -Require $requireAttribution
  $rf = { param($n) $p = $result.PSObject.Properties[$n]; if ($p -and $null -ne $p.Value) { "$($p.Value)" } else { '' } }
  $runnerReason = & $rf 'reason'
  $exitCode = if ($att.ok) { [int]$result.exit } else { 65 }
  if (-not $att.ok) {
    Out-Line "[agentq-cloud] REJECTED the result of ${id}: $($att.why)"
    Write-Journal @{ event = 'cloud-stale-result'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; sha = $head; deltaDigest = $deltaDigest
      resultId = (& $rf 'id'); resultSha = (& $rf 'sha'); resultDeltaDigest = (& $rf 'deltaDigest'); resultExit = (& $rf 'exit'); runnerReason = $runnerReason; reason = $att.why }
  } elseif ($att.attribution -eq 'unattributed') { Out-Line "[agentq-cloud] $($att.why)" }
  # F1: a claimed PASS must be proven by the log (Test-CloudEvidenceComplete). The final upload may still be in flight,
  # so the log is re-read (3 x 2 s) before the run is called incomplete: exit 66 - re-run, not the command's verdict -
  # never the 0 that result.json reported. Only an exit 0 is judged: a non-zero exit is not a pass either way.
  $evidenceWhy = ''
  if ($att.ok -and $exitCode -eq 0) {
    $done = Wait-CloudEvidenceComplete -Log $logTxt -Exit 0 -Reread { Read-Gcs "$Bucket/jobs/$id/log" }
    if ($done.log -and $done.log.Length -gt "$logTxt".Length) { [Console]::Out.Write($done.log.Substring("$logTxt".Length)) }
    $logTxt = $done.log
    if (-not $done.ok) {
      $evidenceWhy = $done.why
      $exitCode = 66
      Out-Line "[agentq-cloud] EVIDENCE INCOMPLETE for ${id}: result.json says exit 0, but $($done.why) (re-read $($done.rereads)x) - exit 66: re-run, this is not the command's verdict"
      Write-Journal @{ event = 'cloud-evidence-incomplete'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; sha = $head; resultExit = 0; logChars = "$logTxt".Length; rereads = $done.rereads; reason = $done.why }
    }
  }
  $ev = if ($exitCode -eq 0) { 'cloud-done' } else { 'cloud-fail' }
  $j = @{ event = $ev; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; command = $cmd
    exit = $exitCode; waitSec = $waitSec; submitSec = $submitSec; holdSec = [double]$result.durSec; durSec = [math]::Round(($end - $t0).TotalSeconds, 1)
    phases = $(if ($result.PSObject.Properties['phases']) { $result.phases } else { @{} }); host = $(if ($result.PSObject.Properties['host']) { $result.host } else { '' }); resumeFrom = $resumeFrom
    attribution = $att.attribution; tree = (& $rf 'tree') }
  if ($null -ne $resumeSec) { $j.resumeSec = $resumeSec }
  # A failing run must NAME WHY (see Get-CloudFailReason): this path used to write no reason at all, which
  # is where 1007 of the 1062 empty `cloud-fail` rows came from.
  if ($ev -eq 'cloud-fail') { $j.reason = Get-CloudFailReason -Exit $exitCode -Phases $result.phases -Refusal $(if (-not $att.ok) { "the result was not this submission's: $($att.why)" } elseif ($runnerReason) { "the runner refused the job: $runnerReason" } else { '' }) }
  if ($evidenceWhy) { $j.reason = "evidence incomplete: result.json said exit 0 but $evidenceWhy - re-run, not the command's verdict" }
  Write-Journal $j
  $ph = $result.PSObject.Properties['phases']; $ph = if ($ph) { $ph.Value } else { $null }
  $P = { param($n) if ($ph -and $ph.PSObject.Properties[$n]) { $ph.$n } else { '-' } }
  Out-Line ("[agentq-cloud] {0} exit={1} total {2:N1}s (upload {3:N1}s, queue->claim {4:N1}s{5}, remote {6:N1}s: sync {7} install {8} run {9})" -f $id, $exitCode, ($end - $t0).TotalSeconds, $submitSec, $waitSec, $(if ($null -ne $resumeSec) { ", resume ${resumeSec}s" } else { '' }), $result.durSec, (& $P 'sync'), (& $P 'install'), (& $P 'run'))
  # Versioned evidence, in the target repo. Never fatal: a repo that cannot take it must not turn a green
  # run red, and the journal row is skipped (loudly) rather than the file being invented.
  try {
    $ev = Save-CloudEvidence -RepoDir $top -JobId $id -Log $logTxt -ExitCode $exitCode -TotalSec (($end - $t0).TotalSeconds) -Purpose $Purpose -Lane $Lane -Region "$Vm, $Project $Zone" -Command $cmd
    Out-Line ("[agentq-cloud] evidence {0} ({1} bytes) -> {2}" -f $ev.logRelative, $ev.logBytes, $(if ($ev.journalAdded) { "$($ev.journalPath) (row appended)" } else { $ev.journalSkipped }))
    if ($ev.runsIgnored) { Out-Line "[agentq-cloud] $($ev.logRelative) is gitignored - the log stays local (no .gitignore edit made)" }
  } catch { [Console]::Error.WriteLine("agentq-cloud: evidence not written ($($_.Exception.Message))") }
  # RETRY: a run whose bundle the workspace could not apply is re-submitted ONCE with a FULL bundle. The
  # claim the base came from is a cache (see WHAT TRAVELS), and re-sending the same thin bundle would die
  # identically - the runner's own message says so ("the client re-sends a full bundle on retry"), and
  # nothing implemented it, so every such job cost a full round trip and reported a bare exit 1.
  # BOUNDED BY CONSTRUCTION: the retry passes -FullBundle, and a -FullBundle run never enters this branch
  # (Test-StaleBundleBase refuses on AlreadyFull), so at most ONE extra job is ever added, and only for the
  # failure this exists to fix. The failed attempt keeps its own journal row and its own evidence row: it
  # really ran, and hiding it would be the kind of silence that costs a later reader an hour. A result that
  # is not this submission's proves nothing about our bundle, so it never triggers the retry.
  if ($att.ok -and (Test-StaleBundleBase -ExitCode ([int]$result.exit) -Log $logTxt -HadThinBundle ([bool]($hasBundle -and $base)) -AlreadyFull $FullBundle)) {
    Out-Line ("[agentq-cloud] the workspace advertised $($base.Substring(0,9)) but could not apply the thin bundle - re-submitting ONCE with a full bundle")
    Write-Journal @{ event = 'cloud-fullbundle-retry'; resource = "cloud:$Ws"; repo = $repoName; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; sha = $head; droppedBase = $base; retrySec = [math]::Round(([DateTime]::UtcNow - $t0).TotalSeconds, 1); reason = 'the workspace advertised a bundle base it could not apply; retrying with a full bundle' }
    # Repair the cache first, best effort, so the NEXT client of this repo does not pay the same failed job.
    $repaired = Repair-StaleBundleClaim -Ws $Ws -Repo $repoName -Bucket $Bucket -BadSha $base
    Out-Line ("[agentq-cloud] claim dropped $($base.Substring(0,9)): $repaired")
    & pwsh -NoProfile -File $PSCommandPath @argv '-FullBundle' '--' @Rest
    exit $LASTEXITCODE
  }
  exit $exitCode
} catch {
  $ErrorActionPreference = $prevEap
  $reason = "$($_.Exception.Message)".Substring(0, [math]::Min(300, "$($_.Exception.Message)".Length))
  Write-Journal @{ event = 'cloud-fail'; resource = "cloud:$Ws"; purpose = $Purpose; lane = $Lane; kind = 'cloud'; id = $id; reason = $reason; submitted = $submitted }
  [Console]::Error.WriteLine("agentq-cloud: $($_.Exception.Message)")
  # Submitted, then the client side died (network, a stream that never came back): the run DID happen on
  # the workspace, so its evidence still belongs in the repo - with what this terminal knew, and a pointer
  # to the canonical log object. NOT submitted is not a cloud run, and writes no evidence.
  if ($submitted) {
    try {
      $partial = Get-Variable -Name logTxt -ValueOnly -ErrorAction SilentlyContinue
      if (-not $partial) { $partial = "# no log was streamed for job $id - read gs://$CtlProject-devcloud-jobs/jobs/$id/log`n" }
      $ev = Save-CloudEvidence -RepoDir $top -JobId $id -Log $partial -ExitCode -1 -TotalSec ([math]::Round(([DateTime]::UtcNow - $t0).TotalSeconds, 1)) -Purpose $Purpose -Lane $Lane -Region "$Vm, $Project $Zone" -Command $cmd
      Out-Line ("[agentq-cloud] evidence {0} ({1} bytes) -> {2}" -f $ev.logRelative, $ev.logBytes, $(if ($ev.journalAdded) { "$($ev.journalPath) (row appended)" } else { $ev.journalSkipped }))
    } catch { [Console]::Error.WriteLine("agentq-cloud: evidence not written ($($_.Exception.Message))") }
  }
  if (-not $submitted) {
    try {
      # A CLIENT-side transport stall never reached the workspace, so the workspace is healthy and must
      # not be marked down - that would send the next run of this repo local for no reason (measured
      # 2026-12-17: the socket hung locally while ws-codai-2 was answering nothing because nothing asked).
      # The same holds for a HEAD that moved under the submit (spec v2): a local race, not the workspace.
      $dm = if ($reason -match '^http stalled \d+s' -or $reason -match '^HEAD moved from ') { 0 }
        elseif ($reason -match '-> 404|was not found') { [math]::Max($DownMin, 120) }
        else { $DownMin }
      if ($dm -gt 0) {
        New-Item -ItemType Directory -Force $DownDir | Out-Null
        $d = [ordered]@{ ws = $Ws; since = [DateTime]::UtcNow.ToString('o'); until = [DateTime]::UtcNow.AddMinutes($dm).ToString('o'); reason = $reason }
        [IO.File]::WriteAllText("$DownFile.tmp", ($d | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false)); Move-Item -Force "$DownFile.tmp" $DownFile
      }
    } catch {}
    exit 4
  }
  exit 3
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
