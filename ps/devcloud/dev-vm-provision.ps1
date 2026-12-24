# Provision a dev-cloud workspace VM by CLONING an existing one.
#
# WHY THIS EXISTS (2026-12-16): agents kept asking for "my own workspace" for the codai-shared repos and the
# answer was "there is no provisioning path" - a repo-wide search found NO creator for `ws-*`, and the only
# file that even names the shape is the cost guard (ps/hooks/guard-dev-vm.ps1). This script is that missing
# path, built the only way that cannot guess: it reads an EXISTING workspace's live configuration with
# `gcloud compute instances describe` (read-only) and derives the create command from it - same image/disk,
# machine type, service account, scopes, network/subnet, tags and metadata, minus the instance-specific keys.
#
# SAFETY
#   - DRY RUN by default: it prints the exact command and creates nothing.
#   - -Apply requires a TIME-BOXED ticket (the same one the cost guard honours):
#       { "resource": "anywhere", "not_after": "<ISO-8601 UTC>" }  (or an approvals array)
#     in C:\Users\vladu\.codai\dev-vm-approval.json (override with -Ticket).
#   - Always SPOT + instance-termination-action=STOP: the guard allows SPOT without a ticket because a
#     preemptible VM stops instead of billing an on-demand rate, and the ticket is still required here so a
#     forgotten VM has a named teardown deadline.
#   - REGISTRATION is printed, not written: add the workspace to `cloudRegistry` (project+zone) and to
#     `cloudWorkspaces` (which repos may use it) in ps/bin/agentq-config.json, then land the change; the
#     runner resolves the VM name as `ws-<workspace>` (agentq-cloud.ps1:167) and reads those two keys.
#
# USAGE
#   pwsh -NoProfile -File ps/devcloud/dev-vm-provision.ps1 -Source agentq-win -Name agentq-win-2
#   pwsh -NoProfile -File ps/devcloud/dev-vm-provision.ps1 -Source agentq-win -Name agentq-win-2 -Apply
#   # cross-project: read ws-codai where it lives, create ws-codai-b2 in the devcloud project
#   pwsh -NoProfile -File ps/devcloud/dev-vm-provision.ps1 -Source codai -Project codai-training -Zone europe-north1-b `
#     -Name codai-b2 -TargetProject dragos-devcloud -TargetZone europe-west1-b `
#     -ServiceAccount devcloud-ws@dragos-devcloud.iam.gserviceaccount.com -Standard -Apply
param(
  [Parameter(Mandatory = $true)][string]$Source,   # existing workspace name WITHOUT the ws- prefix, e.g. agentq-win
  [Parameter(Mandatory = $true)][string]$Name,     # new workspace name, WITHOUT the ws- prefix
  [string]$Project = 'codai-training',
  [string]$Zone = 'europe-west4-a',
  [string]$Ticket = (Join-Path $env:USERPROFILE '.codai\dev-vm-approval.json'),
  # Extra labels merged onto the clone's copied ones. The autoscaler passes `devcloud-burst=<ws>` here so
  # a burst node is discoverable by ONE `instances list --filter labels.devcloud-burst=<ws>` (2026-12-17).
  [string]$ExtraLabels = '',
  # Toolchains to UNION into the clone's copied `devcloud-toolchains` list (comma list, e.g. `python-uv`).
  # A clone otherwise inherits the source's list verbatim, and a missing toolchain fails silently at
  # gate time (measured 2026-12-17: no `uv` -> gate:codai1-pool-suite dies on `No module named 'fakeredis'`).
  [string]$ExtraToolchains = '',
  # -Standard creates an on-demand VM instead of the SPOT default. Used for the parked RESERVE nodes of
  # the cloud autoscaler: a preemption on a reserve would trade a queue for a run that dies mid-gate.
  [switch]$Standard,
  # CROSS-CAPACITY overrides (2026-12-17). The billing account is under an account-wide quota clamp
  # (CPUS=32 / N2D=8 / C4D=8 / PREEMPTIBLE=0 in EVERY region and project - measured on 10 projects),
  # so a clone of a 64-vCPU c4d workspace cannot even be created. These flags clone the SHAPE
  # (metadata, service account, network) onto a machine the clamp allows: c2d-standard-32 fits C2D_CPUS=32.
  [string]$MachineType = '',
  [string]$BootDiskType = '',
  [string]$BootImage = '',
  [string]$BootImageProject = '',
  [string]$TargetZone = '',
  # CROSS-PROJECT (2026-12-24): -Project/-Zone name where the SOURCE workspace lives (it is only read);
  # -TargetProject is where the clone is created. Measured 2026-12-23: every region of codai-training
  # was either full (N2 32/32) or out of disk quota (DISKS_TOTAL_GB 2012/2048 from parked clones),
  # while the devcloud control project dragos-devcloud (job bucket, secrets, devcloud-ws SA and the
  # devcloudSelfSuspend role already there) had its whole EU quota free. Default = -Project.
  [string]$TargetProject = '',
  # The VM service account. Default = the source VM's. Pass the TARGET project's own workspace SA when
  # cloning across projects (devcloud-ws@<target>): an SA from another project needs extra grants.
  [string]$ServiceAccount = '',
  # Boot disk size override (GB). The source's size is copied otherwise; pd-balanced counts against
  # SSD_TOTAL_GB (250 per region under the clamp), so a 300 GB clone must shrink to use it.
  [int]$BootDiskSizeGb = 0,
  # SET the toolchain list (replaces the copied `devcloud-toolchains`); -ExtraToolchains still unions.
  # A lane primary cloned from another workspace must not inherit that workspace's toolchains.
  [string]$Toolchains = $null,
  [string]$SubnetUrl = '',
  # Deliver the runner files from a LOCAL directory instead of copying the source VM's metadata values:
  # keys runner-agent / spec-marker / startup-script are read from <dir>/runner-agent.mjs etc., and a
  # missing key in the source metadata is ADDED (ws-codai has no spec-marker key while the repo runner
  # statically imports it).
  [string]$MainScriptsDir = '',
  [switch]$Apply
)
$ErrorActionPreference = 'Stop'
if ($Name -match '^ws-') { throw "pass the workspace name without the ws- prefix (got '$Name')" }
$srcVm = "ws-$Source"; $newVm = "ws-$Name"
$tp = $(if ($TargetProject) { $TargetProject } else { $Project })
$setToolchains = $PSBoundParameters.ContainsKey('Toolchains')

# gcloud DICT/LIST flags split on ',' - a VALUE holding a comma (`devcloud-toolchains=android-jdk21,python-uv`)
# broke every spawn that unioned a toolchain (measured 2026-12-23: "Bad syntax for dict arg: [python-uv]").
# `gcloud topic escaping`: a value starting with ^D^ uses D as the delimiter instead. Pure (the suite calls it).
function Join-GcloudDict([string[]]$pairs) {
  $items = @($pairs | Where-Object { $null -ne $_ })
  $all = ($items -join '')
  if (-not ($all.Contains(','))) { return ($items -join ',') }
  foreach ($d in '~', '|', '#', ';', '!', '@') { if (-not $all.Contains($d)) { return ('^' + $d + '^' + ($items -join $d)) } }
  throw 'no free delimiter for a gcloud dict value (every candidate occurs in the metadata)'
}
# Labels: the clone's copied labels, then -ExtraLabels (a key overrides the copied one; `key=` with an empty
# value REMOVES it), and `ws` always rewritten. A lane primary cloned from another workspace must not keep
# that workspace's `devcloud-burst=<stem>` (the burst-discovery label). Pure (the suite calls it).
function Merge-Labels($copied, [string]$extra, [string]$wsName) {
  $m = [ordered]@{}
  if ($copied) { foreach ($p in $copied.PSObject.Properties) { $m[$p.Name] = "$($p.Value)" } }
  foreach ($kv in @("$extra" -split ',' | Where-Object { $_.Trim() })) {
    $k, $v = $kv.Trim() -split '=', 2
    if ($null -eq $v -or $v -eq '') { $m.Remove($k) } else { $m[$k] = $v }
  }
  $m['ws'] = $wsName
  @($m.Keys | ForEach-Object { "$_=$($m[$_])" })
}

function Show-Plan([string[]]$argv) {
  'DRY RUN - nothing was created. The exact command:'
  ''
  '  gcloud compute instances create ' + $newVm + ' `'
  $argv | ForEach-Object { '    ' + $_ + ' `' }
  ''
  '  (argv length: ' + (($argv -join ' ').Length) + ' chars - Windows caps a command line near 32767)'
  ''
  "After the create: bind projects/$tp/roles/devcloudSelfSuspend on the instance (idle self-suspend)."
  ''
  'Register it (then land the config change):'
  "  cloudRegistry.'$Name'   = { project = '$tp'; zone = '$tz' }"
  "  cloudWorkspaces.'<repo>' = [ ..., '$Name' ]"
}

# 1. READ the source VM (read-only; the cost guard never fires on describe).
$raw = @(& gcloud compute instances describe $srcVm --project $Project --zone $Zone --format=json 2>&1) -join "`n"
if ($LASTEXITCODE -ne 0) { throw "could not describe $srcVm in $Project/$Zone (exit $LASTEXITCODE): $raw" }
$vm = $raw | ConvertFrom-Json

# 2. DERIVE the create arguments from what the live VM actually runs.
$mt = [string]($vm.machineType -split '/')[-1]
if ($MachineType) { $mt = $MachineType }
$boot = @($vm.disks) | Where-Object { $_.boot } | Select-Object -First 1
if (-not $boot) { throw "$srcVm has no boot disk in its description" }
# A create cannot source a DISK (`--boot-disk-image=<.../disks/x>` is refused) - it needs the IMAGE the disk
# came from. The instance description names the disk; the disk description names the image. Measured
# 2026-12-16 on ws-agentq-win: disks[0].source = .../disks/ws-agentq-win and the DISK carries sourceImage.
$bootDiskArg = $null
$bootTypeArg = @()
if ($BootImage) { $bootDiskArg = @("--image=$BootImage") + $(if ($BootImageProject) { @("--image-project=$BootImageProject") }) } elseif ($boot.source) {
  $dRaw = @(& gcloud compute disks describe $boot.source --project $Project --zone $Zone --format=json 2>$null) -join "`n"
  if ($LASTEXITCODE -eq 0 -and $dRaw) {
    $d = $dRaw | ConvertFrom-Json
    # FLAG NAMES (measured 2026-12-17): `--boot-disk-image` is NOT accepted by `instances create` (the batch died
    # with `unrecognized arguments: --boot-disk-image=...` after the length fix). The accepted forms are
    # `--image=<name> --image-project=<p>` for a global image (parsed out of the disk's sourceImage URL) and
    # `--source-snapshot=<url>` for a snapshot lineage.
    if ($d.sourceImage) {
      $m = [regex]::Match("$($d.sourceImage)", 'projects/([^/]+)/global/images/([^/]+)$')
      if ($m.Success) { $bootDiskArg = @("--image=$($m.Groups[2].Value)", "--image-project=$($m.Groups[1].Value)") }
      else { $bootDiskArg = @("--image=$($d.sourceImage)") }
    }
    elseif ($d.sourceSnapshot) { $bootDiskArg = @("--source-snapshot=$($d.sourceSnapshot)") }
    # The DISK's own `type` is the resource (`.../diskTypes/pd-balanced`); the INSTANCE's disk entry reports the
    # CLASS (`PERSISTENT`), and gcloud resolved that as a disk type and refused the create (measured
    # 2026-12-17: "Invalid value for field 'resource.disks[0].initializeParams.diskType' ... cannot be found").
    # Only pass the flag when the resource name parses; otherwise let the image's default stand.
    $dt = [regex]::Match("$($d.type)", 'diskTypes/([A-Za-z0-9-]+)$')
    if ($dt.Success) { $bootTypeArg = @("--boot-disk-type=$($dt.Groups[1].Value)") }
  }
}
# The override applies on EVERY path (2026-12-24). It used to sit inside the disk-describe branch, so a
# caller passing -BootImage (the autoscaler always does) had -BootDiskType silently ignored and every burst
# got the image default (pd-standard) while cloudAutoscale.bootDiskType said pd-balanced.
if ($BootDiskType) { $bootTypeArg = @("--boot-disk-type=$BootDiskType") }
if (-not $bootDiskArg) { throw "cannot derive a boot image for ${srcVm}: its disk has no sourceImage/sourceSnapshot - snapshot it (gcloud compute snapshots create) and pass the snapshot, or set --image-family/--image-project by hand" }
$sa = @($vm.serviceAccounts)[0]
$saEmail = $(if ($ServiceAccount) { $ServiceAccount } else { [string]$sa.email })
$nic = @($vm.networkInterfaces)[0]
$subnet = [string]$nic.subnetwork
$tz = $(if ($TargetZone) { $TargetZone } else { $Zone })
if ($SubnetUrl) { $subnet = $SubnetUrl }
elseif ($tz -ne $Zone -or $tp -ne $Project) {
  # CROSS-REGION / CROSS-PROJECT clone: the subnet URL names the SOURCE project and region. On the
  # auto-mode `default` network every region of every project has a subnet literally named `default`;
  # rewrite both segments. A custom subnet cannot be guessed - the caller passes -SubnetUrl.
  if ($subnet -notmatch 'regions/[^/]+/subnetworks/default$') { throw "cross-region/project clone needs -SubnetUrl: source subnet is '$subnet'" }
  $tgtRegion = ($tz -replace '-[a-z]$', '')
  $subnet = $subnet -replace 'regions/[^/]+/subnetworks/default$', "regions/$tgtRegion/subnetworks/default"
  $subnet = $subnet -replace '/projects/[^/]+/regions/', "/projects/$tp/regions/"
}
$tags = (@($vm.tags.items) | Where-Object { $_ }) -join ','
$diskGb = $(if ($BootDiskSizeGb -gt 0) { $BootDiskSizeGb } else { [int][math]::Round([double]$boot.diskSizeGb) })

# @($bootDiskArg) keeps the image flags FLAT: a nested array element would be splatted as one argument.
$argv = @(
  "--project=$tp", "--zone=$tz",
  "--machine-type=$mt"
) + @($bootDiskArg) + @(
  "--boot-disk-size=$($diskGb)GB"
) + @($bootTypeArg) + @(
  "--network-interface=subnet=$subnet"
)
# SPOT by default (the guard allows it WITHOUT a ticket, and a preempted VM stops instead of billing at
# an on-demand rate). -Standard skips these flags: an on-demand node survives preemption, worth it for a
# parked reserve whose whole job is to be available the moment a queue appears.
if (-not $Standard) { $argv += @('--provisioning-model=SPOT', '--instance-termination-action=STOP') }
if ($saEmail) { $argv += "--service-account=$saEmail" }
if (@($sa.scopes).Count) { $argv += "--scopes=$((@($sa.scopes) -join ','))" }
if ($tags) { $argv += "--tags=$tags" }
# IDENTITY IS REWRITTEN, not copied (2026-12-17): `ws` (label) and `devcloud-ws` (metadata) name the workspace
# the RUNNER claims jobs for. Copied verbatim they made every clone register as the SOURCE workspace (measured:
# ws-codai-2 described itself as ws=codai and a job addressed to codai-2 had no claimant at all).
$lbl = @(Merge-Labels $vm.labels $ExtraLabels $Name)
if ($lbl.Count) { $argv += "--labels=$(Join-GcloudDict $lbl)" }
# metadata: carry the workspace's own keys, never the per-instance ones (fingerprints, ssh keys accumulate).
$skipMeta = 'fingerprint', 'ssh-keys', 'instance-id', 'startup-script-state'
$metaFiles = @()
if ($vm.metadata -and $vm.metadata.items) {
  # LONG VALUES GO THROUGH A FILE. MEASURED 2026-12-17: the first real batch failed every create with
  # `Program 'python.exe' failed to run ... The filename or extension is too long` - the metadata carries the
  # whole runner-agent JS (~10 KB), and Windows caps a command line at ~32 KB, so gcloud could not even start.
  # Anything over 1 KB is written to a temp file and passed as `--metadata-from-file=<key>=<file>`, which has no
  # such limit; short keys stay inline where they are readable in the command.
  $inline = @()
  $metaOverride = @{}
if ($MainScriptsDir) {
  $map = @{ 'runner-agent' = 'runner-agent.mjs'; 'spec-marker' = 'spec-marker.mjs'; 'startup-script' = 'workspace-startup.sh' }
  foreach ($k in $map.Keys) { $p = Join-Path $MainScriptsDir $map[$k]; if (Test-Path -LiteralPath $p) { $metaOverride[$k] = [IO.File]::ReadAllText($p) } }
}
$items = @($vm.metadata.items | Where-Object { $_.key -and ($_.key -notin $skipMeta) })
foreach ($k in $metaOverride.Keys) { if (-not (@($items | ForEach-Object key) -contains $k)) { $items += [pscustomobject]@{ key = $k; Value = '' } } }
foreach ($it in $items) {
    $val = if ($it.key -eq 'devcloud-ws') { $Name } elseif ($metaOverride.ContainsKey($it.key)) { $metaOverride[$it.key] } else { "$($it.Value)" }
    # TOOLCHAIN UNION (2026-12-17): the toolchain list is COPIED from the source VM, so a node cloned from a
    # workspace whose list predates a toolchain silently lacks it - measured: ws-codai-6 carried
    # `devcloud-toolchains=android-jdk21` only, and every land gate on it failed gate:codai1-pool-suite with
    # `ModuleNotFoundError: No module named 'fakeredis'` (the gate prefers `uv`, a python-uv toolchain
    # install). Union the caller's extras in instead of trusting the source.
    # PSBoundParameters, not `$null -ne `$Toolchains`: a [string] parameter turns $null into '' (measured in the dry run:
    # every clone lost its copied list and kept only the -ExtraToolchains union).
    if ($it.key -eq 'devcloud-toolchains' -and $setToolchains) { $val = "$Toolchains" }
    if ($it.key -eq 'devcloud-toolchains' -and $ExtraToolchains) {
      $have = @("$val" -split ',' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
      foreach ($tc in @($ExtraToolchains -split ',' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })) {
        if ($have -notcontains $tc) { $have += $tc }
      }
      $val = ($have -join ',')
    }
    if ("$val".Length -gt 1024) {
      $f = Join-Path ([IO.Path]::GetTempPath()) ("vmmeta-$($it.key)-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt')
      [IO.File]::WriteAllText($f, "$val")
      $metaFiles += "$($it.key)=$f"
    } else {
      $inline += "$($it.key)=$val"
    }
  }
  if (($ExtraToolchains -or $setToolchains) -and -not (@($items | ForEach-Object key) -contains 'devcloud-toolchains')) {
    $inline += "devcloud-toolchains=$((@(("$Toolchains,$ExtraToolchains") -split ',' | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() } | Select-Object -Unique)) -join ',')"
  }
  $mi = @($inline)
  if ($mi) { $argv += "--metadata=$(Join-GcloudDict $mi)" }
  # ONE flag for every file-backed key. gcloud declares --metadata-from-file with argparse's default 'store'
  # action (lib/googlecloudsdk/api_lib/compute/metadata_utils.py; --metadata is StoreOnceAction), so a REPEATED
  # flag keeps only its LAST occurrence: that, not an unreliable create, is why ws-codai-6 got spec-marker but
  # no runner-agent on 2026-12-17. Joined, the first boot already sees the whole bootstrap.
  if ($metaFiles.Count) { $argv += "--metadata-from-file=$(Join-GcloudDict $metaFiles)" }
}

# 3. GATES: the name must be free, the ticket must be live, and -Apply must be explicit.
$exists = @(& gcloud compute instances describe $newVm --project $tp --zone $tz --format=name 2>$null)
if ($LASTEXITCODE -eq 0 -and $exists) { throw "$newVm already exists in $tp/$tz" }
if (-not (Test-Path $Ticket)) { Show-Plan $argv; throw "no ticket at $Ticket - create it before -Apply" }
$t = Get-Content $Ticket -Raw | ConvertFrom-Json
# ARRAY FIRST (measured 2026-12-21): on a root-array ticket file `$t.approvals` member-enumerates into one
# $null per entry, which is truthy, so four real tickets were read as four empty ones and no entry was ever
# live. Same test as the cost guard (ps/hooks/guard-dev-vm.ps1): the property must exist on the object.
$entries = if ($t -is [array]) { @($t) } elseif ($t.PSObject.Properties['approvals']) { @($t.approvals) } else { @($t) }
$live = @($entries | Where-Object { $_.not_after -and ([datetime]$_.not_after).ToUniversalTime() -gt [datetime]::UtcNow })
if (-not $live.Count) { Show-Plan $argv; throw "the ticket at $Ticket has no live entry (not_after in the future)" }
if (-not $Apply) { Show-Plan $argv; 'ticket: live until ' + ([datetime]$live[0].not_after).ToUniversalTime().ToString('u'); return }

# 4. CREATE (only here, only SPOT, only with a live ticket) and verify by reading the new VM back.
'creating ' + $newVm + ' from ' + $srcVm + ' (' + $mt + ', ' + $(if ($Standard) { 'STANDARD' } else { 'SPOT' }) + ', ' + $tz + ') ...'
& gcloud compute instances create $newVm @argv
if ($LASTEXITCODE -ne 0) { throw "create failed with exit $LASTEXITCODE" }
$back = @(& gcloud compute instances describe $newVm --project $tp --zone $tz --format=json 2>&1) -join "`n"
$nv = $back | ConvertFrom-Json
"created: $($nv.name) status=$($nv.status) machine=$([string]($nv.machineType -split '/')[-1]) spot=$($nv.scheduling.provisioningModel) zone=$tz"
# SELF-SUSPEND BINDING (measured 2026-12-21 on ws-adonivo): the runner suspends the VM itself after
# devcloud-idle-min, and that call needs the custom role devcloudSelfSuspend bound ON THE INSTANCE
# (spec/job.md, "Idle and suspend"). An instance IAM policy is not part of `describe`, so a clone never
# inherited it: the first idle suspend of ws-adonivo was refused (Required 'compute.instances.suspend'
# permission) and the VM kept running and billing until it was suspended by hand. Grant it here, read the
# policy back, and fail loudly at the very end (after the metadata is complete) when it is not there.
$selfSuspendRole = "projects/$tp/roles/devcloudSelfSuspend"
$selfSuspendOk = $false
if ($saEmail) {
  $selfSuspendMember = "serviceAccount:$saEmail"
  & gcloud compute instances add-iam-policy-binding $newVm --project $tp --zone $tz --member $selfSuspendMember --role $selfSuspendRole --format=none --quiet 2>&1 | Out-Null
  $grantExit = $LASTEXITCODE
  $pol = $null
  try { $pol = (@(& gcloud compute instances get-iam-policy $newVm --project $tp --zone $tz --format=json 2>$null) -join "`n") | ConvertFrom-Json } catch { $pol = $null }
  $polBindings = @(if ($pol -and $pol.PSObject.Properties['bindings']) { $pol.bindings })
  $selfSuspendOk = (@($polBindings | Where-Object { $_ -and $_.role -eq $selfSuspendRole -and @($_.members) -contains $selfSuspendMember }).Count -gt 0)
  'self-suspend binding: ' + $(if ($selfSuspendOk) { 'present' } else { "MISSING (grant exit $grantExit)" })
} else { 'self-suspend binding: MISSING (the source VM has no service account to bind)' }
# LONG METADATA CHECK. The create now carries every file-backed key in ONE joined --metadata-from-file flag
# (above), so the first boot already runs the whole bootstrap and nothing is restarted. Still verified against
# the API: a key that is missing is applied with add-metadata (also ONE joined flag - measured 2026-12-17 on
# ws-codai-b1, the repeated-flag form answered 'No change requested; skipping update' with the keys absent),
# and only THEN is the VM restarted, so its bootstrap runs with the complete metadata. Refuse loudly when a key
# still is not there, instead of leaving a zombie node that looks RUNNING and never claims a job.
if ($metaFiles.Count) {
  $want = @($metaFiles | ForEach-Object { ($_ -split '=')[0] })
  $mfJoined = Join-GcloudDict $metaFiles
  $chk0 = @(((& gcloud compute instances describe $newVm --project $tp --zone $tz --format=json 2>$null) -join "`n") | ConvertFrom-Json)
  $have0 = @($chk0.metadata.items | ForEach-Object { $_.key })
  $miss0 = @($want | Where-Object { $have0 -notcontains $_ })
  if (-not $miss0.Count) {
    'long metadata present from the create: ' + ($want -join ', ')
  } else {
    'long metadata missing after the create (' + ($miss0 -join ', ') + '): applying with add-metadata...'
    & gcloud compute instances add-metadata $newVm --project $tp --zone $tz "--metadata-from-file=$mfJoined" --quiet | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "add-metadata failed with exit $LASTEXITCODE" }
    $chk = @(((& gcloud compute instances describe $newVm --project $tp --zone $tz --format=json 2>$null) -join "`n") | ConvertFrom-Json)
    $chkKeys = @($chk.metadata.items | ForEach-Object { $_.key })
    $miss1 = @($want | Where-Object { $chkKeys -notcontains $_ })
    if ($miss1.Count) {
      # one confirmation retry: a create that is still settling can drop a just-added key
      Start-Sleep -Seconds 3
      & gcloud compute instances add-metadata $newVm --project $tp --zone $tz "--metadata-from-file=$mfJoined" --quiet | Out-Null
      $chk2 = @(((& gcloud compute instances describe $newVm --project $tp --zone $tz --format=json 2>$null) -join "`n") | ConvertFrom-Json)
      $chkKeys = @($chk2.metadata.items | ForEach-Object { $_.key })
      $miss2 = @($want | Where-Object { $chkKeys -notcontains $_ })
      if ($miss2.Count) { throw ("metadata keys still missing after two add-metadata passes on ${newVm}: " + ($miss2 -join ', ')) }
    }
    'long metadata verified: ' + ($want -join ', ')
    # The VM booted WITHOUT these keys, so its first boot already ran (or skipped) the bootstrap: restart it,
    # CLEANLY. Never `instances reset` here - a reset is a power cut in the middle of the first boot, and ext4
    # had not written that boot's files yet. Measured 2026-12-24 on ws-frontiers (reset ~40 s into its first
    # boot): every /etc/ssh/ssh_host_* key was 0 bytes (sshd: 'no hostkeys available') and `dev` was in
    # /etc/passwd with NO /home/dev, so each later boot skipped useradd and `pnpm config set` died with
    # EACCES - the node never claimed a job. `stop` is an ACPI shutdown that flushes the filesystem first.
    'restarting cleanly (stop + start) so the startup script runs with the COMPLETE metadata...'
    & gcloud compute instances stop $newVm --project $tp --zone $tz --quiet | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "stop failed with exit $LASTEXITCODE" }
    & gcloud compute instances start $newVm --project $tp --zone $tz --quiet | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "start failed with exit $LASTEXITCODE" }
  }
}
'Next: register it in ps/bin/agentq-config.json (cloudRegistry + cloudWorkspaces) and land that change.'
'Teardown when done:  gcloud compute instances delete ' + $newVm + " --project=$tp --zone=$tz --quiet"
if (-not $selfSuspendOk) { throw "$newVm was created but CANNOT SUSPEND ITSELF: the instance binding $selfSuspendRole is missing, so it keeps running (and billing) after every job until someone suspends it. Bind the role to the VM service account on the instance (gcloud compute instances add-iam-policy-binding $newVm --project $tp --zone $tz --member serviceAccount:<vm service account> --role $selfSuspendRole) or suspend the VM now." }
