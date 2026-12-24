<#
.SYNOPSIS
  Create ONE ephemeral devcloud node in Azure: a resource group `dc-<name>` holding a Linux VM `ws-<name>`
  that runs the same runner-agent as the GCE lanes, reaches GCS keylessly, and deletes its own group when idle.

.DESCRIPTION
  Owner decision 2026-12-24: Azure only carries disposable capacity (a subscription can turn read-only at any
  time), on dedicated subscriptions enrolled by azure-estate.ps1, inside the quota they already have.

  - Cell: -Subscription/-Region/-Size, or the best enrolled cell with a free slot (estate state), re-checked
    against the LIVE regional and family quota before anything is created. Quotas are never raised.
  - Gate: the same time-boxed ticket as dev-vm-provision.ps1 (~/.codai/dev-vm-approval.json, a live entry),
    and -Apply. Without -Apply the plan is printed and nothing is created.
  - Node: everything in `dc-<name>` (VM, OS disk, NIC, public IP, NSG with NO inbound rule, VNet), so deleting
    the group leaves nothing behind. The subscription's identity `id-devcloud-runner` is attached and given
    Contributor on THAT group only - what the runner needs to delete itself when idle (cloud/runner-agent.mjs).
  - Bootstrap: cloud-init writes the attributes (/etc/devcloud/attrs/<key>, the keys the GCE metadata carries,
    the runner files included as `runner-agent` / `spec-marker`) and runs cloud/workspace-startup.sh - the same
    bootstrap as a GCE lane, which reads every key through md().
  -Register adds the node to cloudRegistry (provider azure) and to every cloudWorkspaces list holding a member of
  -Stem. devcloud-autoscale.ps1 calls it WITHOUT -Register and registers the node itself (one config writer).
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{1,40}$')][string]$Name,
  [string]$Subscription,
  [string]$Region,
  [string]$Size,
  [string]$Stem,
  [string]$Toolchains = '',
  [int]$IdleMin = -1,
  [double]$MaxHours = -1,
  [string]$ScriptsDir,
  [switch]$Spot,
  [switch]$Register,
  [switch]$Apply,
  [switch]$Json,
  [string]$Ticket = (Join-Path $env:USERPROFILE '.codai\dev-vm-approval.json'),
  [string]$ConfigPath = $(if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json' })
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot 'azure-common.ps1')

# --- pure helpers (the suite calls them) ------------------------------------------------------------------
function ConvertTo-GzB64([byte[]]$bytes) {
  $ms = [IO.MemoryStream]::new()
  $gz = [IO.Compression.GZipStream]::new($ms, [IO.Compression.CompressionLevel]::Optimal)
  $gz.Write($bytes, 0, $bytes.Length); $gz.Dispose()
  [Convert]::ToBase64String($ms.ToArray())
}
# The cloud-config: one file per attribute (base64, so no YAML quoting can bend a value), the runner files
# compressed, and the bootstrap as the only command. Azure caps custom data at 64 KiB; callers check the size.
function New-NodeCloudInit($attrs, $files) {
  $sb = [Text.StringBuilder]::new()
  [void]$sb.AppendLine('#cloud-config')
  [void]$sb.AppendLine('write_files:')
  foreach ($k in @($attrs.Keys)) {
    [void]$sb.AppendLine("- path: /etc/devcloud/attrs/$k")
    [void]$sb.AppendLine('  encoding: b64')
    [void]$sb.AppendLine("  content: $([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$($attrs[$k])")))")
    [void]$sb.AppendLine("  permissions: '0644'")
  }
  foreach ($f in @($files)) {
    [void]$sb.AppendLine("- path: $($f.path)")
    [void]$sb.AppendLine('  encoding: gz+b64')
    [void]$sb.AppendLine("  content: $(ConvertTo-GzB64 $f.bytes)")
    [void]$sb.AppendLine("  permissions: '$($f.mode)'")
  }
  [void]$sb.AppendLine('runcmd:')
  [void]$sb.AppendLine('- [ bash, /opt/devcloud/workspace-startup.sh ]')
  $sb.ToString()
}
# Pick the first enrolled cell with a free node slot, after the nodes already standing there. Pure.
function Select-NodeCell($state, $occupied, [string]$sub, [string]$region) {
  foreach ($sk in @($state.subscriptions.Keys)) {
    if ($sub -and $sk -ne $sub) { continue }
    $e = $state.subscriptions[$sk]
    if ("$($e.state)" -ne 'Enabled') { continue }
    foreach ($c in @($e.cells)) {
      if (-not $c) { continue }
      if ($region -and "$($c.region)" -ne $region) { continue }
      $used = 0; $key = "$sk|$($c.region)"
      if ($occupied -and $occupied.ContainsKey($key)) { $used = [int]$occupied[$key] }
      if ([int]$c.slots - $used -ge 1) { return [pscustomobject]@{ subscription = $sk; tenant = "$($e.tenant)"; region = "$($c.region)"; size = "$($c.size)"; vcpus = [int]$c.vcpus; family = "$($c.family)" } }
    }
  }
  $null
}

# --- inputs ------------------------------------------------------------------------------------------------
$state = Read-EstateState
if (-not @($state.subscriptions.Keys).Count) { Warn 'az-provision: no enrolled subscription (azure-estate.ps1 enroll / discover)'; exit 2 }
$idle = $(if ($IdleMin -ge 0) { $IdleMin } else { [int]$pol.idleMin })
$maxH = $(if ($MaxHours -gt 0) { $MaxHours } else { [double]$pol.maxHours })
$scripts = $(if ($ScriptsDir) { $ScriptsDir } else { "$($pol.scriptsDir)" })
foreach ($fn in 'runner-agent.mjs', 'spec-marker.mjs', 'workspace-startup.sh') {
  if (-not (Test-Path -LiteralPath (Join-Path $scripts $fn))) { Warn "az-provision: $fn missing in $scripts"; exit 2 }
}
$rg = "dc-$Name"; $vm = "ws-$Name"

# The tenants of the enrolled subscriptions: sign in to each one we may need (the app, never the owner).
$occupied = @{}
foreach ($sk in @($state.subscriptions.Keys)) {
  $e = $state.subscriptions[$sk]
  if ("$($e.state)" -ne 'Enabled' -or ($Subscription -and $sk -ne $Subscription)) { continue }
  $c = Connect-App "$($e.tenant)"
  if (-not $c.ok) { Warn "az-provision: sign-in to $($e.tenant) failed: $($c.why)"; continue }
  $gl = Invoke-Az @('group', 'list', '--subscription', $sk, '--query', "[?starts_with(name, 'dc-')].{name:name,location:location}") $AppCli
  foreach ($g in @($gl.obj)) { if ($g) { $k = "$sk|$($g.location)"; $occupied[$k] = 1 + $(if ($occupied.ContainsKey($k)) { $occupied[$k] } else { 0 }); if ($g.name -eq $rg) { Warn "az-provision: $rg already exists in $sk"; exit 3 } } }
}
$cell = $null
if ($Subscription -and $Region -and $Size) {
  $e = $state.subscriptions[$Subscription]
  if (-not $e) { Warn "az-provision: $Subscription is not enrolled"; exit 2 }
  $cell = [pscustomobject]@{ subscription = $Subscription; tenant = "$($e.tenant)"; region = $Region; size = $Size; vcpus = 0; family = '' }
} else { $cell = Select-NodeCell $state $occupied $Subscription $Region }
if (-not $cell) { Warn 'az-provision: no enrolled cell has a free node slot (quota is never raised; enroll or create another subscription)'; exit 4 }
$sub = $state.subscriptions[$cell.subscription]

# Live quota, right before the create: the survey is a snapshot, the regional total is the truth.
$u = Invoke-Az @('vm', 'list-usage', '--location', $cell.region, '--subscription', $cell.subscription) $AppCli
if ($u.ok -and $u.obj) {
  $cores = @($u.obj | Where-Object { "$($_.name.value)" -eq 'cores' }) | Select-Object -First 1
  $need = $(if ($cell.vcpus -gt 0) { $cell.vcpus } else { 8 })
  if ($cores -and ([double]$cores.limit - [double]$cores.currentValue) -lt $need) { Warn "az-provision: $($cell.region) has $([double]$cores.limit - [double]$cores.currentValue) free vCPU < $need (live)"; exit 4 }
}

# --- the node's attributes (the same keys the GCE metadata carries, plus the Azure identity of the node) ----
$attrs = [ordered]@{
  'devcloud-provider'           = 'azure'
  'devcloud-bucket'             = "$($pol.bucket)"
  'devcloud-ws'                 = $Name
  'devcloud-idle-min'           = "$idle"
  'devcloud-max-hours'          = "$maxH"
  'devcloud-secret-project'     = "$($pol.secretProject)"
  'devcloud-toolchains'         = $Toolchains
  'devcloud-turbo-api'          = "$($pol.turboApi)"
  'devcloud-clean-keep'         = ''
  'node-version'                = "$($pol.nodeVersion)"
  'pnpm-version'                = "$($pol.pnpmVersion)"
  'devcloud-vm-name'            = $vm
  'devcloud-azure-subscription' = $cell.subscription
  'devcloud-azure-region'       = $cell.region
  'devcloud-azure-rg'           = $rg
  'devcloud-azure-client-id'    = "$($sub.mi.clientId)"
  'devcloud-azure-resource'     = "api://$($pol.appId)"
  'devcloud-gcp-audience'       = "$($sub.wif.audience)"
  'devcloud-gcp-sa'             = "$($pol.gcpServiceAccount)"
}
$files = @(
  [pscustomobject]@{ path = '/etc/devcloud/attrs/runner-agent'; bytes = [IO.File]::ReadAllBytes((Join-Path $scripts 'runner-agent.mjs')); mode = '0644' },
  [pscustomobject]@{ path = '/etc/devcloud/attrs/spec-marker'; bytes = [IO.File]::ReadAllBytes((Join-Path $scripts 'spec-marker.mjs')); mode = '0644' },
  [pscustomobject]@{ path = '/opt/devcloud/workspace-startup.sh'; bytes = [IO.File]::ReadAllBytes((Join-Path $scripts 'workspace-startup.sh')); mode = '0755' }
)
$ci = New-NodeCloudInit $attrs $files
$ciBytes = [Text.Encoding]::UTF8.GetByteCount($ci)
if ($ciBytes -gt 65535) { Warn "az-provision: cloud-init is $ciBytes bytes > 64 KiB custom data limit"; exit 2 }

$plan = [ordered]@{ name = $Name; vm = $vm; resourceGroup = $rg; subscription = $cell.subscription; tenant = $cell.tenant; region = $cell.region; size = $cell.size; spot = [bool]$Spot; idleMin = $idle; maxHours = $maxH; cloudInitBytes = $ciBytes; toolchains = $Toolchains }
Say ("plan: {0} in {1}/{2} size {3}{4}, idle {5} min, max {6} h, cloud-init {7} B" -f $vm, $cell.subscription, $cell.region, $cell.size, $(if ($Spot) { ' SPOT' } else { '' }), $idle, $maxH, $ciBytes)

# --- gates: the cost ticket (same reading as dev-vm-provision.ps1) and -Apply ----------------------------------
if (-not (Test-Path -LiteralPath $Ticket)) { Warn "az-provision: no ticket at $Ticket"; exit 5 }
$t = Get-Content -LiteralPath $Ticket -Raw | ConvertFrom-Json
$entries = if ($t -is [array]) { @($t) } elseif ($t.PSObject.Properties['approvals']) { @($t.approvals) } else { @($t) }
$live = @($entries | Where-Object { $_.not_after -and ([datetime]$_.not_after).ToUniversalTime() -gt [datetime]::UtcNow })
if (-not $live.Count) { Warn "az-provision: the ticket at $Ticket has no live entry"; exit 5 }
if (-not $Apply) { if ($Json) { $plan | ConvertTo-Json }; Say 'dry run (-Apply creates it)'; exit 0 }

# --- create ------------------------------------------------------------------------------------------------
$pub = @("$HOME\.ssh\id_ed25519.pub", "$HOME\.ssh\id_rsa.pub", (Join-Path $AzHome 'node_ed25519.pub')) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $pub) {
  & ssh-keygen -q -t ed25519 -N '""' -C 'devcloud-azure-node' -f (Join-Path $AzHome 'node_ed25519') 2>&1 | Out-Null
  $pub = Join-Path $AzHome 'node_ed25519.pub'
}
$tags = @('devcloud=ephemeral', "devcloud-ws=$Name", "devcloud-stem=$Stem", "devcloud-created=$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mmZ'))", "devcloud-max-hours=$maxH")
$g = Invoke-Az (@('group', 'create', '--name', $rg, '--location', $cell.region, '--subscription', $cell.subscription, '--tags') + $tags) $AppCli
if (-not $g.ok) { Warn "az-provision: group create failed: $(($g.text -split "`n")[0])"; exit 6 }
# The node deletes only ITS OWN group (Contributor on dc-<name>); the identity has no other write anywhere.
$ra = Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', "$($sub.mi.principalId)", '--assignee-principal-type', 'ServicePrincipal', '--role', 'Contributor', '--scope', "/subscriptions/$($cell.subscription)/resourceGroups/$rg") $AppCli
if (-not $ra.ok) { Warn "az-provision: self-delete grant failed: $(($ra.text -split "`n")[0])" }
$ciFile = Join-Path ([IO.Path]::GetTempPath()) "devcloud-ci-$Name.yaml"
[IO.File]::WriteAllText($ciFile, $ci, [Text.UTF8Encoding]::new($false))
$args2 = @('vm', 'create', '--resource-group', $rg, '--name', $vm, '--location', $cell.region, '--subscription', $cell.subscription,
  '--image', "$($pol.image)", '--size', $cell.size, '--assign-identity', "$($sub.mi.id)", '--custom-data', $ciFile,
  '--admin-username', 'devcloud', '--ssh-key-values', $pub, '--public-ip-sku', 'Standard', '--nsg-rule', 'NONE',
  '--os-disk-size-gb', "$($pol.osDiskGb)", '--storage-sku', "$($pol.storageSku)", '--tags') + $tags
# v6 sizes have no SCSI controller: measured on Dsv6 docs, NVMe is the only disk controller they take.
if ($cell.size -match '_v6$') { $args2 += @('--disk-controller-type', 'NVMe') }
if ($Spot) { $args2 += @('--priority', 'Spot', '--eviction-policy', 'Delete', '--max-price', '-1') }
$sw = [Diagnostics.Stopwatch]::StartNew()
$v = Invoke-Az $args2 $AppCli
Remove-Item -LiteralPath $ciFile -Force -ErrorAction SilentlyContinue
if (-not $v.ok) {
  Warn "az-provision: vm create failed: $(($v.text -split "`n")[0..2] -join ' ')"
  # Nothing half-made stays behind: the group goes, whatever it holds.
  $null = Invoke-Az @('group', 'delete', '--name', $rg, '--subscription', $cell.subscription, '--yes', '--no-wait') $AppCli
  exit 6
}
$plan.createdSec = [int]$sw.Elapsed.TotalSeconds
$plan.publicIp = "$($v.obj.publicIpAddress)"
Say ("created {0} in {1}s ({2}, {3})" -f $vm, $plan.createdSec, $cell.region, $cell.size)
# Third line of defence after the runner's idle self-delete and the in-VM TTL timer, and the only one that
# needs neither the VM nor this machine: Azure itself DEALLOCATES the VM (compute billing stops) one hour
# past its max age. A daily time of day, so it is set to the first such time after the TTL; it lives in the
# node's group and goes with it. The janitor deletes what is left.
$offAt = [DateTime]::UtcNow.AddHours($maxH + 1)
$as = Invoke-Az @('vm', 'auto-shutdown', '--resource-group', $rg, '--name', $vm, '--subscription', $cell.subscription, '--time', $offAt.ToString('HHmm')) $AppCli
$plan.autoShutdownUtc = $(if ($as.ok) { $offAt.ToString('HH:mm') } else { '' })
if (-not $as.ok) { Warn "az-provision: auto-shutdown not set (the TTL timer and the janitor still apply): $(($as.text -split "`n")[0])" }

if ($Register) {
  $ok = $false
  for ($attempt = 1; $attempt -le 4 -and -not $ok; $attempt++) {
    $fs = $null
    try {
      $sw2 = [Diagnostics.Stopwatch]::StartNew()
      while ($null -eq $fs) { try { $fs = [IO.File]::Open("$ConfigPath.lock", [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) } catch { if ($sw2.Elapsed.TotalSeconds -gt 10) { throw 'config lock held too long' }; Start-Sleep -Milliseconds 250 } }
      $o = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
      $o.cloudRegistry | Add-Member -NotePropertyName $Name -NotePropertyValue ([pscustomobject]@{ provider = 'azure'; project = $cell.subscription; zone = $cell.region; resourceGroup = $rg; tenant = $cell.tenant; size = $cell.size; createdAt = [DateTime]::UtcNow.ToString('o') }) -Force
      if ($Stem) {
        # Every repo list holding a member of the group (the name minus -<n> / -b<n>, as devcloud-autoscale.ps1).
        foreach ($kp in @($o.cloudWorkspaces.PSObject.Properties)) { $vals = @($kp.Value | ForEach-Object { "$_" }); if (@($vals | Where-Object { ($_ -replace '-(?:b)?\d+$', '') -eq $Stem }).Count -and ($vals -notcontains $Name)) { $kp.Value = @($vals + $Name) } }
      }
      $tmpc = "$ConfigPath.tmp-$PID"
      [IO.File]::WriteAllText($tmpc, ($o | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
      [IO.File]::Move($tmpc, $ConfigPath, $true)
      $ok = $true
    } catch { Warn "az-provision: register attempt $attempt failed: $($_.Exception.Message)"; Start-Sleep -Milliseconds 400 } finally { if ($fs) { $fs.Dispose() } }
  }
  Say $(if ($ok) { "registered $Name (provider azure) in $ConfigPath" } else { "NOT registered - add cloudRegistry.$Name by hand" })
}
if ($Json) { $plan | ConvertTo-Json }
