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
param(
  [Parameter(Mandatory = $true)][string]$Source,   # existing workspace name WITHOUT the ws- prefix, e.g. agentq-win
  [Parameter(Mandatory = $true)][string]$Name,     # new workspace name, WITHOUT the ws- prefix
  [string]$Project = 'codai-training',
  [string]$Zone = 'europe-west4-a',
  [string]$Ticket = (Join-Path $env:USERPROFILE '.codai\dev-vm-approval.json'),
  # Extra labels merged onto the clone's copied ones. The autoscaler passes `devcloud-burst=<ws>` here so
  # a burst node is discoverable by ONE `instances list --filter labels.devcloud-burst=<ws>` (2026-12-17).
  [string]$ExtraLabels = '',
  # -Standard creates an on-demand VM instead of the SPOT default. Used for the parked RESERVE nodes of
  # the cloud autoscaler: a preemption on a reserve would trade a queue for a run that dies mid-gate.
  [switch]$Standard,
  [switch]$Apply
)
$ErrorActionPreference = 'Stop'
if ($Name -match '^ws-') { throw "pass the workspace name without the ws- prefix (got '$Name')" }
$srcVm = "ws-$Source"; $newVm = "ws-$Name"

function Show-Plan([string[]]$argv) {
  'DRY RUN - nothing was created. The exact command:'
  ''
  '  gcloud compute instances create ' + $newVm + ' `'
  $argv | ForEach-Object { '    ' + $_ + ' `' }
  ''
  '  (argv length: ' + (($argv -join ' ').Length) + ' chars - Windows caps a command line near 32767)'
  ''
  'Register it (then land the config change):'
  "  cloudRegistry.'$Name'   = { project = '$Project'; zone = '$Zone' }"
  "  cloudWorkspaces.'<repo>' = [ ..., '$Name' ]"
}

# 1. READ the source VM (read-only; the cost guard never fires on describe).
$raw = @(& gcloud compute instances describe $srcVm --project $Project --zone $Zone --format=json 2>&1) -join "`n"
if ($LASTEXITCODE -ne 0) { throw "could not describe $srcVm in $Project/$Zone (exit $LASTEXITCODE): $raw" }
$vm = $raw | ConvertFrom-Json

# 2. DERIVE the create arguments from what the live VM actually runs.
$mt = [string]($vm.machineType -split '/')[-1]
$boot = @($vm.disks) | Where-Object { $_.boot } | Select-Object -First 1
if (-not $boot) { throw "$srcVm has no boot disk in its description" }
# A create cannot source a DISK (`--boot-disk-image=<.../disks/x>` is refused) - it needs the IMAGE the disk
# came from. The instance description names the disk; the disk description names the image. Measured
# 2026-12-16 on ws-agentq-win: disks[0].source = .../disks/ws-agentq-win and the DISK carries sourceImage.
$bootDiskArg = $null
$bootTypeArg = @()
if ($boot.source) {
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
if (-not $bootDiskArg) { throw "cannot derive a boot image for ${srcVm}: its disk has no sourceImage/sourceSnapshot - snapshot it (gcloud compute snapshots create) and pass the snapshot, or set --image-family/--image-project by hand" }
$sa = @($vm.serviceAccounts)[0]
$nic = @($vm.networkInterfaces)[0]
$subnet = [string]$nic.subnetwork
$tags = (@($vm.tags.items) | Where-Object { $_ }) -join ','

# @($bootDiskArg) keeps the image flags FLAT: a nested array element would be splatted as one argument.
$argv = @(
  "--project=$Project", "--zone=$Zone",
  "--machine-type=$mt"
) + @($bootDiskArg) + @(
  "--boot-disk-size=$([math]::Round([double]$boot.diskSizeGb))GB"
) + @($bootTypeArg) + @(
  "--network-interface=subnet=$subnet"
)
# SPOT by default (the guard allows it WITHOUT a ticket, and a preempted VM stops instead of billing at
# an on-demand rate). -Standard skips these flags: an on-demand node survives preemption, worth it for a
# parked reserve whose whole job is to be available the moment a queue appears.
if (-not $Standard) { $argv += @('--provisioning-model=SPOT', '--instance-termination-action=STOP') }
if ($sa.email) { $argv += "--service-account=$($sa.email)" }
if (@($sa.scopes).Count) { $argv += "--scopes=$((@($sa.scopes) -join ','))" }
if ($tags) { $argv += "--tags=$tags" }
# IDENTITY IS REWRITTEN, not copied (2026-12-17): `ws` (label) and `devcloud-ws` (metadata) name the workspace
# the RUNNER claims jobs for. Copied verbatim they made every clone register as the SOURCE workspace (measured:
# ws-codai-2 described itself as ws=codai and a job addressed to codai-2 had no claimant at all).
$lbl = @()
if ($vm.labels) { $lbl += @($vm.labels.PSObject.Properties | ForEach-Object { if ($_.Name -eq 'ws') { "ws=$Name" } else { "$($_.Name)=$($_.Value)" } }) }
if ($ExtraLabels) { $lbl += @($ExtraLabels -split ',' | Where-Object { $_.Trim() }) }
if ($lbl.Count) { $argv += "--labels=$($lbl -join ',')" }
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
  foreach ($it in ($vm.metadata.items | Where-Object { $_.key -and ($_.key -notin $skipMeta) })) {
    $val = if ($it.key -eq 'devcloud-ws') { $Name } else { "$($it.Value)" }
    if ("$val".Length -gt 1024) {
      $f = Join-Path ([IO.Path]::GetTempPath()) ("vmmeta-$($it.key)-" + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.txt')
      [IO.File]::WriteAllText($f, "$val")
      $metaFiles += "$($it.key)=$f"
    } else {
      $inline += "$($it.key)=$val"
    }
  }
  $mi = @($inline)
  if ($mi) { $argv += "--metadata=$($mi -join ',')" }
  foreach ($mf in $metaFiles) { $argv += "--metadata-from-file=$mf" }
}

# 3. GATES: the name must be free, the ticket must be live, and -Apply must be explicit.
$exists = @(& gcloud compute instances describe $newVm --project $Project --zone $Zone --format=name 2>$null)
if ($LASTEXITCODE -eq 0 -and $exists) { throw "$newVm already exists in $Project/$Zone" }
if (-not (Test-Path $Ticket)) { Show-Plan $argv; throw "no ticket at $Ticket - create it before -Apply" }
$t = Get-Content $Ticket -Raw | ConvertFrom-Json
$entries = if ($t.approvals) { @($t.approvals) } elseif ($t -is [array]) { @($t) } else { @($t) }
$live = @($entries | Where-Object { $_.not_after -and ([datetime]$_.not_after).ToUniversalTime() -gt [datetime]::UtcNow })
if (-not $live.Count) { Show-Plan $argv; throw "the ticket at $Ticket has no live entry (not_after in the future)" }
if (-not $Apply) { Show-Plan $argv; 'ticket: live until ' + ([datetime]$live[0].not_after).ToUniversalTime().ToString('u'); return }

# 4. CREATE (only here, only SPOT, only with a live ticket) and verify by reading the new VM back.
'creating ' + $newVm + ' from ' + $srcVm + ' (' + $mt + ', SPOT) ...'
& gcloud compute instances create $newVm @argv
if ($LASTEXITCODE -ne 0) { throw "create failed with exit $LASTEXITCODE" }
$back = @(& gcloud compute instances describe $newVm --project $Project --zone $Zone --format=json 2>&1) -join "`n"
$nv = $back | ConvertFrom-Json
"created: $($nv.name) status=$($nv.status) machine=$([string]($nv.machineType -split '/')[-1]) spot=$($nv.scheduling.provisioningModel) zone=$Zone"
'Next: register it in ps/bin/agentq-config.json (cloudRegistry + cloudWorkspaces) and land that change.'
'Teardown when done:  gcloud compute instances delete ' + $newVm + " --project=$Project --zone=$Zone --quiet"
