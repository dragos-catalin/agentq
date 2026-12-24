<#
.SYNOPSIS
  The Azure estate for EPHEMERAL devcloud capacity: identities, tenants, dedicated subscriptions, cells.

.DESCRIPTION
  Owner decision 2026-12-24: Azure carries only what is disposable. A subscription can turn read-only or
  Disabled at any time (it happened to every Azure subscription of the estate on 2026-11-19/20 -
  `ReadOnlyDisabledSubscription`), so nothing stateful lives there: the queue, bundles, results and secrets
  stay in GCP (gs://dragos-devcloud-devcloud-jobs, Secret Manager), and an Azure node deletes itself when it
  goes idle. Only DEDICATED subscriptions are used (no other resources in them), billed to the Programoria LTD
  / KDWN billing profile, so a billing or spend problem there can never take a production subscription down.
  Quotas are never raised: placement only uses what each subscription x region already has free.

  Identities (verb `identity`, idempotent, run once by the owner's az login):
    devcloud@programoria.com   a plain member user (no directory role) for people and the portal.
    codwen-devcloud            a MULTI-TENANT app + service principal with a certificate: what every
                               automated call runs as (no MFA, no re-login). Linking another tenant is one
                               admin-consent link (verb `link-tenant`); after it, subscriptions are created
                               there and enrolled with no manual step.
  Both hold the billing role "Azure subscription creator" on the KDWN invoice section.

  Verbs
    identity                 create/verify the user, the app, its SP + certificate, the billing roles
    login [-Tenant t]        sign the app in (private AZURE_CONFIG_DIR; the owner's az context is untouched)
    link-tenant -Tenant t    print the admin-consent link for a new tenant; once consented, -Apply records it
    enroll -Subscription s   prepare one subscription (providers, core group + lock, runner identity, WIF)
    survey / discover        re-measure the cells / enroll everything the app can reach, mark the rest unusable
    new-subscription -Name n create a subscription on the KDWN invoice section and enroll it
    delete-node -Name ws     delete the node group dc-<ws> (idempotent, as the app; the autoscaler's janitor)
    sweep                    delete dc-* groups nobody accounts for (unregistered > 30 min, or past max-hours + 2 h)
    tick                     discover + sweep, one at a time: what devcloud-autoscale.ps1 -All runs every 15 min
    status                   identities, linked tenants, enrolled subscriptions

  Everything is read-only unless -Apply is given.
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)][ValidateSet('identity', 'login', 'link-tenant', 'enroll', 'survey', 'discover', 'new-subscription', 'delete-node', 'sweep', 'tick', 'status')][string]$Verb = 'status',
  [string]$Tenant,
  [string]$Subscription,
  [string]$Name,
  [switch]$Force,
  [switch]$Apply,
  [switch]$Json,
  [string]$ConfigPath = $(if ($env:AGENTQ_CONFIG) { $env:AGENTQ_CONFIG } else { Join-Path $env:USERPROFILE '.copilot\bin\agentq-config.json' })
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3

. (Join-Path $PSScriptRoot 'azure-common.ps1')

# A password that satisfies every Entra complexity rule, from a CSPRNG. Pure (the suite calls it).
function New-StrongPassword([int]$length = 40) {
  $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '-_.~!#%^*+=')
  $all = ($sets -join '')
  $chars = [Collections.Generic.List[char]]::new()
  foreach ($s in $sets) { $chars.Add($s[[Security.Cryptography.RandomNumberGenerator]::GetInt32($s.Length)]) }
  while ($chars.Count -lt $length) { $chars.Add($all[[Security.Cryptography.RandomNumberGenerator]::GetInt32($all.Length)]) }
  # Fisher-Yates so the four guaranteed classes do not always sit at the front.
  for ($i = $chars.Count - 1; $i -gt 0; $i--) { $j = [Security.Cryptography.RandomNumberGenerator]::GetInt32($i + 1); $t = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $t }
  -join $chars
}
# The name of a billing role assignment as the API itself names them (`<roleDefinitionId>_<principalId>`,
# read from the invoice section 2026-12-24), so a re-run PUTs the same resource instead of adding a twin. Pure.
function Get-BillingAssignmentName([string]$roleId, [string]$principalId) { "$($roleId.ToLowerInvariant())_$($principalId.ToLowerInvariant())" }
# Why a node group must go, or $null (the Azure half of the janitor, 2026-12-24). A dc-<ws> group nobody can
# account for: not in the registry as an Azure node of THIS subscription and older than 30 min (a spawn that
# never registered), or older than its own devcloud-max-hours tag + 2 h (the in-node idle delete, the TTL
# timer and the autoscaler all missed it). The tag is the clock, so a lost registry still converges. Pure.
function Get-SweepReason([string]$rgName, $tags, $registry, [string]$sub, [datetime]$nowUtc) {
  if ($rgName -notmatch '^dc-(.+)$') { return $null }
  $ws = $Matches[1]
  $tag = { param($k) if ($tags -and $tags.PSObject.Properties[$k]) { "$($tags.$k)" } else { '' } }
  $created = $null; $tp = [datetime]::MinValue
  $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
  if ((& $tag 'devcloud-created') -and [datetime]::TryParse((& $tag 'devcloud-created'), [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$tp)) { $created = $tp }
  $maxH = 12.0; $mh = 0.0
  if ([double]::TryParse((& $tag 'devcloud-max-hours'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$mh) -and $mh -gt 0) { $maxH = $mh }
  $e = $(if ($registry -and $registry.ContainsKey($ws)) { $registry[$ws] } else { $null })
  $registered = $e -and $e.PSObject.Properties['provider'] -and "$($e.provider)" -eq 'azure' -and "$($e.project)" -eq $sub
  if ($created -and ($nowUtc - $created).TotalHours -gt ($maxH + 2)) { return ("older than its max {0} h + 2 h" -f $maxH) }
  if (-not $registered -and (-not $created -or ($nowUtc - $created).TotalMinutes -gt 30)) { return 'not registered (an orphan of a spawn that never registered, or of a lost registry)' }
  $null
}
# The admin-consent link that creates the app's service principal in another tenant. Pure.
function Get-ConsentUrl([string]$tenantId, [string]$appId) { "https://login.microsoftonline.com/$tenantId/adminconsent?client_id=$appId" }

# Store a value as a NEW version of a Secret Manager secret (created on first use). The value goes through a
# temp file that is deleted at once: never on a command line, never printed.
function Set-GcpSecret([string]$project, [string]$name, [string]$value) {
  & gcloud secrets describe $name --project $project --format='value(name)' 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    & gcloud secrets create $name --project $project --replication-policy=automatic '--labels=owner=devcloud,kind=azure-identity' --quiet 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "could not create secret $project/$name" }
  }
  $tmp = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($tmp, $value)
    & gcloud secrets versions add $name --project $project --data-file=$tmp --quiet 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "could not add a version to secret $project/$name" }
  } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}
function Get-GcpSecret([string]$project, [string]$name) {
  $v = & gcloud secrets versions access latest --secret $name --project $project 2>$null
  if ($LASTEXITCODE -ne 0) { return $null }
  ($v -join "`n")
}
# Owner-only ACL on a file that holds a private key.
function Protect-File([string]$path) {
  & icacls $path /inheritance:r /grant:r "$($env:USERNAME):(R,W)" 2>&1 | Out-Null
}

# --- identity --------------------------------------------------------------------------------------------
function Invoke-Identity {
  $report = [ordered]@{}
  # 1. the user
  $u = Invoke-Az @('ad', 'user', 'show', '--id', $pol.user, '--query', '{id:id,upn:userPrincipalName,enabled:accountEnabled}')
  if (-not ($u.ok -and $u.obj)) {
    if (-not $Apply) { Say "user $($pol.user): MISSING (would create; -Apply)"; $report.user = 'missing' }
    else {
      $pw = New-StrongPassword
      $mail = ($pol.user -split '@')[0]
      $body = @{ accountEnabled = $true; displayName = $pol.userName; mailNickname = $mail; userPrincipalName = $pol.user; passwordProfile = @{ forceChangePasswordNextSignIn = $false; password = $pw } }
      $r = Invoke-ArmRest 'POST' 'https://graph.microsoft.com/v1.0/users' $body
      if (-not $r.ok) { throw "user create failed: $($r.text -replace '(?i)"password"\s*:\s*"[^"]*"', '"password":"***"')" }
      # The password is stored BEFORE anything else can fail, and never printed.
      Set-GcpSecret $pol.secretProject $pol.userSecret $pw
      $pw = $null
      $u = Invoke-Az @('ad', 'user', 'show', '--id', $pol.user, '--query', '{id:id,upn:userPrincipalName,enabled:accountEnabled}')
      Say "user $($pol.user): created ($($u.obj.id)); password in Secret Manager $($pol.secretProject)/$($pol.userSecret)"
    }
  } else {
    Say "user $($pol.user): present ($($u.obj.id))"
    # A user whose password never reached Secret Manager (a failed store after the create) gets a fresh one.
    # Set first, then stored: a store that fails leaves the secret MISSING, so the next run resets again
    # (self-healing) instead of keeping a secret that no longer matches the directory.
    if ($Apply -and -not (Get-GcpSecret $pol.secretProject $pol.userSecret)) {
      $pw = New-StrongPassword
      $r = Invoke-ArmRest 'PATCH' "https://graph.microsoft.com/v1.0/users/$($u.obj.id)" @{ passwordProfile = @{ forceChangePasswordNextSignIn = $false; password = $pw } }
      if (-not $r.ok) { $pw = $null; throw "password reset failed: $(($r.text -split "`n")[0])" }
      Set-GcpSecret $pol.secretProject $pol.userSecret $pw
      $pw = $null
      Say "  password reset; stored in Secret Manager $($pol.secretProject)/$($pol.userSecret)"
    }
  }
  $userId = $(if ($u.ok -and $u.obj) { $u.obj.id } else { '' })
  $report.userId = $userId

  # 2. the multi-tenant app, its service principal and a certificate credential
  $app = Get-AppIdentity
  if (-not $app) {
    if (-not $Apply) { Say "app $($pol.appName): MISSING (would create multi-tenant + SP + certificate; -Apply)" }
    else {
      $c = Invoke-Az @('ad', 'app', 'create', '--display-name', $pol.appName, '--sign-in-audience', 'AzureADMultipleOrgs', '--query', '{appId:appId,id:id}')
      if (-not $c.ok) { throw "app create failed: $($c.text)" }
      $app = Get-AppIdentity
      Say "app $($pol.appName): created appId=$($app.appId)"
    }
  } else {
    Say "app $($pol.appName): present appId=$($app.appId) audience=$($app.audience)"
    if ($app.audience -ne 'AzureADMultipleOrgs' -and $Apply) {
      $r = Invoke-Az @('ad', 'app', 'update', '--id', $app.appId, '--sign-in-audience', 'AzureADMultipleOrgs')
      if (-not $r.ok) { throw "app audience update failed: $($r.text)" }
      Say "  sign-in audience -> AzureADMultipleOrgs"
    }
  }
  if ($app -and -not $app.spId -and $Apply) {
    $r = Invoke-Az @('ad', 'sp', 'create', '--id', $app.appId, '--query', '{id:id}')
    if (-not $r.ok) { throw "service principal create failed: $($r.text)" }
    $app = Get-AppIdentity
    Say "  service principal created ($($app.spId))"
  }
  if ($app) { $report.appId = $app.appId; $report.spId = $app.spId }
  # The app is also the AUDIENCE of the managed-identity token an Azure node trades at GCP's STS: its
  # identifier URI must exist (api://<appId> is accepted for a multi-tenant app without a verified domain).
  if ($app) {
    $uri = "api://$($app.appId)"
    $cur = Invoke-Az @('ad', 'app', 'show', '--id', $app.appId, '--query', 'identifierUris')
    if (-not ($cur.ok -and @($cur.obj) -contains $uri)) {
      if ($Apply) {
        $r = Invoke-Az @('ad', 'app', 'update', '--id', $app.appId, '--identifier-uris', $uri)
        if (-not $r.ok) { throw "identifier URI update failed: $($r.text)" }
        Say "  identifier URI -> $uri"
      } else { Say "  identifier URI $uri MISSING (would set; -Apply)" }
    } else { Say "  identifier URI: $uri" }
  }
  # The certificate: local PEM (owner-only ACL) + a copy in Secret Manager so another machine can sign in.
  if ($app -and -not (Test-Path -LiteralPath $CertPath)) {
    $fromSecret = Get-GcpSecret $pol.secretProject $pol.certSecret
    if ($fromSecret -and $fromSecret -match 'BEGIN (RSA )?PRIVATE KEY') {
      New-Item -ItemType Directory -Force $AzHome | Out-Null
      [IO.File]::WriteAllText($CertPath, $fromSecret); Protect-File $CertPath
      Say "  certificate restored from Secret Manager -> $CertPath"
    } elseif ($Apply) {
      $r = Invoke-Az @('ad', 'app', 'credential', 'reset', '--id', $app.appId, '--create-cert', '--years', '2', '--append', '--display-name', 'devcloud-automation')
      if (-not $r.ok -or -not $r.obj -or -not $r.obj.fileWithCertAndPrivateKey) { throw "certificate create failed: $($r.text -replace '(?s)-----BEGIN.*?-----END[^-]*-----', '***')" }
      New-Item -ItemType Directory -Force $AzHome | Out-Null
      Move-Item -LiteralPath $r.obj.fileWithCertAndPrivateKey -Destination $CertPath -Force
      Protect-File $CertPath
      Set-GcpSecret $pol.secretProject $pol.certSecret ([IO.File]::ReadAllText($CertPath))
      Say "  certificate created -> $CertPath (copy in Secret Manager $($pol.secretProject)/$($pol.certSecret))"
    } else { Say "  certificate: MISSING locally (would create; -Apply)" }
  } elseif ($app) { Say "  certificate: $CertPath" }

  # 3. billing role "Azure subscription creator" on the KDWN invoice section, for the user and the SP
  $roleId = '30000000-aaaa-bbbb-cccc-100000000006'
  foreach ($pr in @(@{ id = $userId; what = 'user' }, @{ id = $(if ($app) { $app.spId } else { '' }); what = 'app' })) {
    if (-not $pr.id) { continue }
    $name = Get-BillingAssignmentName $roleId $pr.id
    $url = "https://management.azure.com$($pol.billingScope)/billingRoleAssignments/$name`?api-version=2024-04-01"
    $g = Invoke-ArmRest 'GET' $url
    if ($g.ok -and $g.obj) { Say "billing: $($pr.what) is Azure subscription creator on KDWN"; continue }
    if (-not $Apply) { Say "billing: $($pr.what) NOT subscription creator on KDWN (would assign; -Apply)"; continue }
    # MCA assigns through the createBillingRoleAssignment ACTION with a flat body; a PUT on the assignment
    # name is refused as AuthorizationFailed even for the Invoice section owner (measured 2026-12-24).
    $body = @{ principalId = $pr.id; principalTenantId = $pol.homeTenant; roleDefinitionId = "$($pol.billingScope)/billingRoleDefinitions/$roleId" }
    $r = Invoke-ArmRest 'POST' "https://management.azure.com$($pol.billingScope)/createBillingRoleAssignment?api-version=2024-04-01" $body
    if (-not $r.ok) { throw "billing role assignment for the $($pr.what) failed: $($r.text)" }
    Say "billing: $($pr.what) -> Azure subscription creator on KDWN (assigned)"
  }
  $report
}

# --- GCP workload identity federation (the node's managed identity becomes the devcloud SA, keyless) -----
# One provider per Azure TENANT: the token issuer is https://sts.windows.net/<tenant>/. Pure.
function Get-WifProviderId([string]$tenantId) { 't-' + $tenantId.ToLowerInvariant().Substring(0, 8) }
function Get-WifAudience([string]$tenantId) { "//iam.googleapis.com/projects/$($pol.gcpProjectNumber)/locations/global/workloadIdentityPools/$($pol.wifPool)/providers/$(Get-WifProviderId $tenantId)" }
function Get-WifMember([string]$principalId) { "principal://iam.googleapis.com/projects/$($pol.gcpProjectNumber)/locations/global/workloadIdentityPools/$($pol.wifPool)/subject/$principalId" }
function Initialize-WifTenant([string]$tenantId, [string]$appId) {
  $prov = Get-WifProviderId $tenantId
  & gcloud iam workload-identity-pools describe $pol.wifPool --location=global --project $pol.gcpProject --format='value(state)' 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    & gcloud iam workload-identity-pools create $pol.wifPool --location=global --project $pol.gcpProject '--display-name=Azure devcloud nodes' --quiet 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'WIF pool create failed' }
  }
  & gcloud iam workload-identity-pools providers describe $prov "--workload-identity-pool=$($pol.wifPool)" --location=global --project $pol.gcpProject --format='value(state)' 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    # Audience = the app's identifier URI: only a token minted FOR our app is accepted, and the IAM binding
    # below names each managed identity by its object id, so another principal of the tenant gets nothing.
    & gcloud iam workload-identity-pools providers create-oidc $prov "--workload-identity-pool=$($pol.wifPool)" --location=global --project $pol.gcpProject `
      "--display-name=Azure tenant $($tenantId.Substring(0, 8))" "--issuer-uri=https://sts.windows.net/$tenantId/" "--allowed-audiences=api://$appId" `
      '--attribute-mapping=google.subject=assertion.sub,attribute.tid=assertion.tid,attribute.oid=assertion.oid' "--attribute-condition=assertion.tid == '$tenantId'" --quiet 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "WIF provider create failed for tenant $tenantId" }
  }
  $prov
}
function Grant-WifSubject([string]$principalId) {
  $member = Get-WifMember $principalId
  $pj = (@(& gcloud iam service-accounts get-iam-policy $pol.gcpServiceAccount --project $pol.gcpProject --format=json 2>$null) -join "`n")
  if ($pj -and $pj.Contains($member)) { return $member }
  & gcloud iam service-accounts add-iam-policy-binding $pol.gcpServiceAccount --project $pol.gcpProject --role roles/iam.workloadIdentityUser "--member=$member" --condition=None --quiet 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "WIF binding failed for $principalId" }
  $member
}

# --- dedicated-subscription gate and cells (pure helpers first; the suite calls them) ---------------------
# Anything outside our own resource groups means the subscription is NOT dedicated. NetworkWatcherRG is what
# Azure itself creates the first time a VNet appears in a region.
function Get-ForeignResources($resources) {
  @($resources | Where-Object { $_ -and -not ("$($_.resourceGroup)" -match '^(?i)(rg-devcloud-core|dc-[a-z0-9-]+|networkwatcherrg)$') })
}
# One region's cell: the first preferred size whose FAMILY and the REGIONAL total both have room, that the
# subscription may deploy there, capped by free Standard public IPs (every node needs one for egress).
function Select-RegionCell([string]$region, $usages, $skus, [string[]]$preferred, $pipFree) {
  $u = @{}
  foreach ($x in @($usages)) { if ($x -and $x.name) { $u["$($x.name.value)".ToLowerInvariant()] = [double]$x.limit - [double]$x.currentValue } }
  $cores = $(if ($u.ContainsKey('cores')) { $u['cores'] } else { 0 })
  foreach ($size in @($preferred)) {
    $sku = @($skus | Where-Object { $_ -and $_.name -eq $size }) | Select-Object -First 1
    if (-not $sku) { continue }
    $blocked = @($sku.restrictions | Where-Object { $_ -and $_.type -eq 'Location' -and "$($_.reasonCode)" -eq 'NotAvailableForSubscription' })
    if ($blocked.Count) { continue }
    $vcpu = [int](@($sku.capabilities | Where-Object { $_ -and $_.name -eq 'vCPUs' } | ForEach-Object { $_.value }) | Select-Object -First 1)
    if ($vcpu -le 0) { continue }
    $fam = "$($sku.family)".ToLowerInvariant()
    $famFree = $(if ($u.ContainsKey($fam)) { $u[$fam] } else { 0 })
    $slots = [int][math]::Floor([math]::Min($cores, $famFree) / $vcpu)
    if ($null -ne $pipFree) { $slots = [int][math]::Min($slots, [double]$pipFree) }
    if ($slots -lt 1) { continue }
    return [ordered]@{ region = $region; size = $size; vcpus = $vcpu; family = "$($sku.family)"; slots = $slots; coresFree = $cores; familyFree = $famFree; pipFree = $pipFree; spotFree = $(if ($u.ContainsKey('lowprioritycores')) { $u['lowprioritycores'] } else { 0 }) }
  }
  $null
}
function Get-PublicIpFree($netUsages) {
  $n = @($netUsages | Where-Object { $_ -and $_.name -and "$($_.name.value)" -eq 'StandardSkuPublicIpAddresses' }) | Select-Object -First 1
  if (-not $n) { $n = @($netUsages | Where-Object { $_ -and $_.name -and "$($_.name.value)" -eq 'PublicIPAddresses' }) | Select-Object -First 1 }
  if (-not $n) { return $null }
  [double]$n.limit - [double]$n.currentValue
}
# Live cells of one subscription, every region in parallel (read-only, as the app).
function Get-SubscriptionCells([string]$subId) {
  $cli = $AppCli; $q = "[?contains('$((@($pol.sizes)) -join ',')', name)]"; $azPy = Get-AzPython
  $raw = @($pol.regions) | ForEach-Object -ThrottleLimit 6 -Parallel {
    $env:AZURE_CONFIG_DIR = $using:cli
    $py = $using:azPy
    if ($py) { $env:AZ_INSTALLER = 'MSI' }
    # The same direct-python call as Invoke-Az (az.cmd re-parses arguments through cmd).
    $az = { param([string[]]$x) if ($py) { & $py -IBm azure.cli @x 2>$null } else { & az @x 2>$null } }
    $r = $_
    [pscustomobject]@{
      region = $r
      usage  = (@(& $az @('vm', 'list-usage', '--location', $r, '--subscription', $using:subId, '--only-show-errors', '-o', 'json')) -join "`n")
      net    = (@(& $az @('network', 'list-usages', '--location', $r, '--subscription', $using:subId, '--only-show-errors', '-o', 'json')) -join "`n")
      skus   = (@(& $az @('vm', 'list-skus', '--location', $r, '--resource-type', 'virtualMachines', '--subscription', $using:subId, '--query', $using:q, '--only-show-errors', '-o', 'json')) -join "`n")
    }
  }
  $cells = @()
  foreach ($x in @($raw | Sort-Object { [array]::IndexOf(@($pol.regions), $_.region) })) {
    try { $u = $x.usage | ConvertFrom-Json; $n = $x.net | ConvertFrom-Json; $k = $x.skus | ConvertFrom-Json } catch { continue }
    $cell = Select-RegionCell $x.region $u $k @($pol.sizes) (Get-PublicIpFree $n)
    if ($cell) { $cells += [pscustomobject]$cell }
  }
  $cells
}

# --- enroll one subscription ------------------------------------------------------------------------------
function Wait-ProviderRegistered([string]$subId, [string[]]$namespaces) {
  foreach ($ns in $namespaces) {
    $s = Invoke-Az @('provider', 'show', '--namespace', $ns, '--subscription', $subId, '--query', 'registrationState') $AppCli
    if ($s.ok -and "$($s.obj)" -eq 'Registered') { continue }
    $null = Invoke-Az @('provider', 'register', '--namespace', $ns, '--subscription', $subId) $AppCli
  }
  $deadline = [DateTime]::UtcNow.AddMinutes(6)
  while ([DateTime]::UtcNow -lt $deadline) {
    $pending = @($namespaces | Where-Object { $s = Invoke-Az @('provider', 'show', '--namespace', $_, '--subscription', $subId, '--query', 'registrationState') $AppCli; -not ($s.ok -and "$($s.obj)" -eq 'Registered') })
    if (-not $pending.Count) { return $true }
    Start-Sleep -Seconds 10
  }
  $false
}
function Invoke-Enroll([string]$subId, [string]$tenantHint = '') {
  $res = [ordered]@{ subscription = $subId; ok = $false; why = '' }
  if (@($pol.exclude) -contains $subId) { $res.why = 'on the exclusion list (production)'; Warn "enroll: $subId $($res.why) - refused"; return $res }
  $appId = "$($pol.appId)"
  if (-not $appId) { $res.why = 'no app id in the policy (identity -Apply)'; Warn "enroll: $($res.why)"; return $res }
  if (-not $script:State) { $script:State = Read-EstateState }
  # 0. OWNER grants, when the owner's own az login sees the subscription (it does for every subscription made
  #    in the home tenant by hand); a subscription the app created itself already has the app as Owner.
  # The tenant discover found the subscription in wins: a subscription lent from ANOTHER account is invisible to
  # the owner's az login below, and enrolling it against the home tenant would sign the app in to the wrong one.
  $tenantId = $(if ($tenantHint) { $tenantHint } else { $Tenant })
  $own = Invoke-Az @('account', 'show', '--subscription', $subId, '--query', '{id:id,name:name,state:state,tenantId:tenantId}')
  if ($own.ok -and $own.obj) {
    $tenantId = $own.obj.tenantId
    $app = $(if ($tenantId -eq $pol.homeTenant) { Get-AppIdentity } else { $null })
    if ($app) {
      $uid = (Invoke-Az @('ad', 'user', 'show', '--id', $pol.user, '--query', 'id')).obj
      foreach ($pr in @(@{ id = $app.spId; type = 'ServicePrincipal' }, @{ id = "$uid"; type = 'User' })) {
        if (-not $pr.id) { continue }
        $have = Invoke-Az @('role', 'assignment', 'list', '--assignee', $pr.id, '--scope', "/subscriptions/$subId", '--role', 'Owner', '--query', 'length(@)')
        if ($have.ok -and [int]$have.obj -gt 0) { continue }
        if (-not $Apply) { Say "  would grant Owner on $subId to the $($pr.type) $($pr.id)"; continue }
        $g = Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', $pr.id, '--assignee-principal-type', $pr.type, '--role', 'Owner', '--scope', "/subscriptions/$subId")
        if (-not $g.ok) { $res.why = "Owner grant failed: $(($g.text -split "`n")[0])"; Warn "enroll: $($res.why)"; return $res }
        Say "  Owner on $subId -> $($pr.type) $($pr.id)"
      }
    }
  }
  if (-not $tenantId) { $tenantId = $pol.homeTenant }
  # 1. everything else runs AS THE APP: exactly what the unattended discover will do later.
  $c = Connect-App $tenantId
  if (-not $c.ok) { $res.why = "app sign-in to $tenantId failed: $($c.why)"; Warn "enroll: $($res.why)"; return $res }
  $sub = Invoke-Az @('account', 'show', '--subscription', $subId, '--query', '{id:id,name:name,state:state,tenantId:tenantId}') $AppCli
  # A fresh Owner grant takes a while to reach a new sign-in (RBAC propagation): re-sign-in for up to 3 min.
  $waitUntil = [DateTime]::UtcNow.AddMinutes(3)
  while ($Apply -and -not ($sub.ok -and $sub.obj) -and [DateTime]::UtcNow -lt $waitUntil) {
    Start-Sleep -Seconds 20
    $c = Connect-App $tenantId
    $sub = Invoke-Az @('account', 'show', '--subscription', $subId, '--query', '{id:id,name:name,state:state,tenantId:tenantId}') $AppCli
  }
  if (-not ($sub.ok -and $sub.obj)) { $res.why = 'the app cannot see the subscription (no role on it)'; Warn "enroll: $subId $($res.why)"; return $res }
  if ("$($sub.obj.state)" -ne 'Enabled') { $res.why = "state $($sub.obj.state)"; Warn "enroll: $subId is $($sub.obj.state) - not usable"; return $res }
  $resources = Invoke-Az @('resource', 'list', '--subscription', $subId, '--query', '[].{id:id,type:type,resourceGroup:resourceGroup}') $AppCli
  $foreign = @(Get-ForeignResources @($resources.obj))
  if ($foreign.Count -and -not $Force) { $res.why = "not dedicated: $($foreign.Count) foreign resource(s), e.g. $($foreign[0].type) in $($foreign[0].resourceGroup)"; Warn "enroll: $subId $($res.why)"; return $res }
  Say "enroll $subId ($($sub.obj.name)) in tenant $tenantId"
  if (-not $Apply) { Say '  dedicated: yes; would register providers, create rg-devcloud-core + id-devcloud-runner, federate it, survey cells (-Apply)'; $res.ok = $true; $res.why = 'dry run'; return $res }
  # 2. providers, tag, core group (locked), the node identity
  if (-not (Wait-ProviderRegistered $subId @('Microsoft.Compute', 'Microsoft.Network', 'Microsoft.ManagedIdentity', 'Microsoft.DevTestLab'))) { Warn '  providers still registering - nodes will wait for them' }
  # devcloud@ (the estate's human account, for the portal) is Owner of every home-tenant subscription. Step 0 can
  # only do that when the owner's own login sees the subscription; one the app created itself it does not.
  if ($tenantId -eq $pol.homeTenant -and "$($pol.userObjectId)") {
    $ug = Invoke-Az @('role', 'assignment', 'create', '--assignee-object-id', "$($pol.userObjectId)", '--assignee-principal-type', 'User', '--role', 'Owner', '--scope', "/subscriptions/$subId") $AppCli
    if (-not $ug.ok -and $ug.text -notmatch 'RoleAssignmentExists|already exists') { Warn "  Owner for $($pol.user) not granted (the estate works without it): $(($ug.text -split "`n")[0])" }
  }
  $null = Invoke-Az @('tag', 'update', '--resource-id', "/subscriptions/$subId", '--operation', 'Merge', '--tags', 'devcloud=ephemeral') $AppCli
  $g = Invoke-Az @('group', 'create', '--name', 'rg-devcloud-core', '--location', $pol.coreRegion, '--subscription', $subId, '--tags', 'devcloud-managed=true') $AppCli
  if (-not $g.ok) { $res.why = "core group: $(($g.text -split "`n")[0])"; Warn "  $($res.why)"; return $res }
  $locks = Invoke-Az @('lock', 'list', '--resource-group', 'rg-devcloud-core', '--subscription', $subId, '--query', '[].name') $AppCli
  if (-not ($locks.ok -and @($locks.obj) -contains 'devcloud-core-keep')) {
    $l = Invoke-Az @('lock', 'create', '--name', 'devcloud-core-keep', '--lock-type', 'CanNotDelete', '--resource-group', 'rg-devcloud-core', '--subscription', $subId, '--notes', 'devcloud: the node identity lives here; nodes delete only their own dc-* group') $AppCli
    if (-not $l.ok) { Warn "  lock: $(($l.text -split "`n")[0])" }
  }
  $mi = Invoke-Az @('identity', 'show', '--name', 'id-devcloud-runner', '--resource-group', 'rg-devcloud-core', '--subscription', $subId, '--query', '{id:id,clientId:clientId,principalId:principalId}') $AppCli
  if (-not ($mi.ok -and $mi.obj)) {
    $mi = Invoke-Az @('identity', 'create', '--name', 'id-devcloud-runner', '--resource-group', 'rg-devcloud-core', '--location', $pol.coreRegion, '--subscription', $subId, '--tags', 'devcloud-managed=true', '--query', '{id:id,clientId:clientId,principalId:principalId}') $AppCli
    if (-not ($mi.ok -and $mi.obj)) { $res.why = "identity: $(($mi.text -split "`n")[0])"; Warn "  $($res.why)"; return $res }
  }
  # 3. federation: the tenant's provider + this identity as the devcloud service account
  $prov = Initialize-WifTenant $tenantId $appId
  $member = Grant-WifSubject $mi.obj.principalId
  Say "  identity $($mi.obj.clientId) -> $($pol.gcpServiceAccount) via $prov"
  # 4. cells
  $cells = @(Get-SubscriptionCells $subId)
  Say ("  cells: {0} region(s), {1} node slot(s)" -f $cells.Count, (($cells | Measure-Object -Property slots -Sum).Sum))
  $script:State.subscriptions[$subId] = [ordered]@{
    name = "$($sub.obj.name)"; tenant = $tenantId; state = 'Enabled'; enrolledAt = [DateTime]::UtcNow.ToString('o')
    mi = [ordered]@{ id = $mi.obj.id; clientId = $mi.obj.clientId; principalId = $mi.obj.principalId }
    wif = [ordered]@{ provider = $prov; audience = (Get-WifAudience $tenantId); member = $member }
    cells = $cells; surveyedAt = [DateTime]::UtcNow.ToString('o')
  }
  if (-not $script:State.tenants.Contains($tenantId)) { $script:State.tenants[$tenantId] = [ordered]@{ home = $false; linkedAt = [DateTime]::UtcNow.ToString('o') } }
  Write-EstateState $script:State
  $res.ok = $true; $res.why = 'enrolled'
  $res
}

# --- discover: everything the app can reach, enrolled and surveyed with no human step ---------------------
function Invoke-Discover {
  $script:State = Read-EstateState
  $out = [ordered]@{ enrolled = @(); refreshed = @(); unusable = @(); errors = @() }
  $visible = @{}
  foreach ($t in @($script:State.tenants.Keys)) {
    $c = Connect-App $t
    if (-not $c.ok) { $out.errors += "tenant $t`: $($c.why)"; continue }
    foreach ($s in @($c.subscriptions)) {
      if (-not $s.id -or $s.id -eq $t) { continue }   # tenant-level placeholder of --allow-no-subscriptions
      $visible[$s.id] = $s
      if (@($pol.exclude) -contains $s.id) { continue }
      $known = $script:State.subscriptions.Contains($s.id)
      if ("$($s.state)" -ne 'Enabled') {
        if ($known) { $script:State.subscriptions[$s.id].state = "$($s.state)"; $script:State.subscriptions[$s.id].cells = @(); $out.unusable += $s.id }
        continue
      }
      if (-not $known) {
        $r = Invoke-Enroll $s.id $t
        if ($r.ok -and $Apply) { $out.enrolled += $s.id } elseif (-not $r.ok) { $out.errors += "$($s.id): $($r.why)" }
        continue
      }
      $e = $script:State.subscriptions[$s.id]
      $e.state = 'Enabled'
      $e.cells = @(Get-SubscriptionCells $s.id); $e.surveyedAt = [DateTime]::UtcNow.ToString('o')
      $out.refreshed += $s.id
    }
  }
  foreach ($k in @($script:State.subscriptions.Keys)) {
    if (-not $visible.ContainsKey($k) -and $script:State.subscriptions[$k].state -eq 'Enabled') {
      $script:State.subscriptions[$k].state = 'Unreachable'; $script:State.subscriptions[$k].cells = @(); $out.unusable += $k
    }
  }
  if ($Apply) { Write-EstateState $script:State }
  Say ("discover: enrolled {0}, refreshed {1}, unusable {2}, errors {3}" -f @($out.enrolled).Count, @($out.refreshed).Count, @($out.unusable).Count, @($out.errors).Count)
  foreach ($e in @($out.errors)) { Warn "  $e" }
  $out
}

# --- new subscription on the KDWN invoice section (the app is its creator, hence its Owner) ---------------
function Invoke-NewSubscription([string]$name) {
  $res = [ordered]@{ ok = $false; subscription = ''; why = '' }
  $alias = ($name.ToLowerInvariant() -replace '[^a-z0-9-]', '-').Trim('-')
  if (-not $Apply) { Say "would create subscription '$name' (alias $alias) on $($pol.billingScope), then enroll it"; $res.ok = $true; $res.why = 'dry run'; return $res }
  $c = Connect-App $pol.homeTenant
  if (-not $c.ok) { $res.why = "app sign-in failed: $($c.why)"; Warn $res.why; return $res }
  $body = @{ properties = @{ displayName = $name; billingScope = $pol.billingScope; workload = 'Production'; additionalProperties = @{ tags = @{ devcloud = 'ephemeral' } } } }
  $url = "https://management.azure.com/providers/Microsoft.Subscription/aliases/$alias`?api-version=2021-10-01"
  $r = Invoke-ArmRest 'PUT' $url $body $AppCli
  if (-not $r.ok) { $res.why = "alias create failed: $(($r.text -split "`n")[0])"; Warn $res.why; return $res }
  $deadline = [DateTime]::UtcNow.AddMinutes(10)
  $subId = ''
  while ([DateTime]::UtcNow -lt $deadline) {
    $g = Invoke-ArmRest 'GET' $url $null $AppCli
    if ($g.ok -and $g.obj -and "$($g.obj.properties.provisioningState)" -eq 'Succeeded') { $subId = "$($g.obj.properties.subscriptionId)"; break }
    if ($g.ok -and $g.obj -and "$($g.obj.properties.provisioningState)" -eq 'Failed') { break }
    Start-Sleep -Seconds 10
  }
  if (-not $subId) { $res.why = 'alias did not reach Succeeded in 10 min'; Warn $res.why; return $res }
  Say "subscription '$name' created: $subId"
  $res.subscription = $subId
  $e = Invoke-Enroll $subId
  $res.ok = [bool]$e.ok; $res.why = "$($e.why)"
  $res
}

# --- sweep: delete node groups nobody accounts for (Get-SweepReason decides; the janitor's backstop) --------
# Returns the number of groups found to delete, or $null when the registry could not be read (then nothing is
# deleted: an unreadable config must never read as "nothing is registered").
function Invoke-Sweep {
  $st = Read-EstateState
  $reg = @{}
  try { $co = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json; if ($co.PSObject.Properties['cloudRegistry'] -and $co.cloudRegistry) { foreach ($p in $co.cloudRegistry.PSObject.Properties) { $reg[$p.Name] = $p.Value } } }
  catch { Warn "sweep: config unreadable ($($_.Exception.Message)) - nothing deleted"; return $null }
  $now = [DateTime]::UtcNow; $n = 0
  foreach ($s in @($st.subscriptions.Keys)) {
    $e = $st.subscriptions[$s]
    if ("$($e.state)" -ne 'Enabled') { continue }
    $c = Connect-App "$($e.tenant)"
    if (-not $c.ok) { Warn "sweep: sign-in to $($e.tenant) failed: $($c.why)"; continue }
    $gl = Invoke-Az @('group', 'list', '--subscription', $s, '--query', "[?starts_with(name, 'dc-')].{name:name,tags:tags,state:properties.provisioningState}") $AppCli
    if (-not $gl.ok) { Warn "sweep: $s unreadable: $(($gl.text -split "`n")[0])"; continue }
    foreach ($g in @($gl.obj)) {
      if (-not $g -or "$($g.state)" -eq 'Deleting') { continue }
      $why = Get-SweepReason "$($g.name)" $g.tags $reg $s $now
      if (-not $why) { continue }
      $n++
      if (-not $Apply) { Say "would delete $($g.name) in $s - $why"; continue }
      $d = Invoke-Az @('group', 'delete', '--name', $g.name, '--subscription', $s, '--yes', '--no-wait') $AppCli
      if ($d.ok) { Say "deleting $($g.name) in $s - $why" } else { Warn "sweep: delete $($g.name) failed: $(($d.text -split "`n")[0])" }
    }
  }
  Say "sweep: $n group(s) $(if ($Apply) { 'deleted' } else { 'to delete (dry run)' })"
  $n
}

switch ($Verb) {
  'enroll' {
    if (-not $Subscription) { Warn 'enroll needs -Subscription <id>'; exit 2 }
    $r = Invoke-Enroll $Subscription
    if ($Json) { $r | ConvertTo-Json -Depth 8 }
    if (-not $r.ok) { exit 1 }
  }
  'survey' {
    $st = Read-EstateState
    $subs = @(if ($Subscription) { $Subscription } else { @($st.subscriptions.Keys) })
    foreach ($s in $subs) {
      if (-not $st.subscriptions.Contains($s)) { Warn "survey: $s is not enrolled"; continue }
      $e = $st.subscriptions[$s]
      $c = Connect-App $e.tenant
      if (-not $c.ok) { Warn "survey: cannot sign in to $($e.tenant): $($c.why)"; continue }
      $cells = @(Get-SubscriptionCells $s)
      $e.cells = $cells; $e.surveyedAt = [DateTime]::UtcNow.ToString('o')
      Say ("{0} {1}: {2} cell(s), {3} node slot(s)" -f $s, $e.name, $cells.Count, (($cells | Measure-Object -Property slots -Sum).Sum))
      foreach ($cl in $cells) { Say ("  {0,-20} {1,-16} slots={2} cores {3} family {4} ip {5}" -f $cl.region, $cl.size, $cl.slots, $cl.coresFree, $cl.familyFree, $cl.pipFree) }
    }
    if ($Apply) { Write-EstateState $st }
  }
  'discover' { $r = Invoke-Discover; if ($Json) { $r | ConvertTo-Json -Depth 8 } }
  'new-subscription' {
    if (-not $Name) { Warn 'new-subscription needs -Name <display name>'; exit 2 }
    $r = Invoke-NewSubscription $Name
    if ($Json) { $r | ConvertTo-Json -Depth 8 }
    if (-not $r.ok) { exit 1 }
  }
  'delete-node' {
    if (-not $Name) { Warn 'delete-node needs -Name <ws> (the group is dc-<ws>)'; exit 2 }
    $st = Read-EstateState
    $rg = "dc-$Name"; $found = $false
    foreach ($s in @(if ($Subscription) { $Subscription } else { @($st.subscriptions.Keys) })) {
      $tid = $(if ($st.subscriptions.Contains($s)) { "$($st.subscriptions[$s].tenant)" } elseif ($Tenant) { $Tenant } else { $pol.homeTenant })
      $c = Connect-App $tid
      if (-not $c.ok) { Warn "delete-node: sign-in to $tid failed: $($c.why)"; continue }
      $x = Invoke-Az @('group', 'exists', '--name', $rg, '--subscription', $s) $AppCli
      if (-not $x.ok) { Warn "delete-node: $s unreadable: $(($x.text -split "`n")[0])"; continue }
      if ($x.obj -ne $true) { continue }
      $found = $true
      if (-not $Apply) { Say "would delete $rg in $s"; continue }
      $d = Invoke-Az @('group', 'delete', '--name', $rg, '--subscription', $s, '--yes', '--no-wait') $AppCli
      if (-not $d.ok) { Warn "delete-node: delete $rg in $s failed: $(($d.text -split "`n")[0])"; exit 1 }
      Say "deleting $rg in $s (not waiting)"
    }
    if (-not $found) { Say "delete-node: $rg exists in no reachable subscription (already gone)" }
  }
  'sweep' { if ($null -eq (Invoke-Sweep)) { exit 1 } }
  'tick' {
    # The unattended pass devcloud-autoscale.ps1 -All runs every azureEstateTickMin: discover (a subscription
    # created for or lent to the app is enrolled - its core group, identity and federation are created - and a
    # Disabled/read-only/unreachable one stops being placed on), then sweep (node groups nobody accounts for).
    # One at a time: a pass that overruns the next tick is not doubled.
    $lk = "$StatePath.tick.lock"
    New-Item -ItemType Directory -Force (Split-Path $lk) | Out-Null
    $fs = $null
    try { $fs = [IO.File]::Open($lk, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) } catch { Say 'tick: another tick is running - nothing to do'; exit 0 }
    try {
      Say "tick $([DateTime]::UtcNow.ToString('o'))$(if (-not $Apply) { ' (dry run)' })"
      $null = Invoke-Discover
      if ($null -eq (Invoke-Sweep)) { exit 1 }
    } finally { $fs.Dispose() }
  }
  'identity' { $r = Invoke-Identity; if ($Json) { $r | ConvertTo-Json -Depth 6 } }
  'login' {
    $t = $(if ($Tenant) { $Tenant } else { $pol.homeTenant })
    $c = Connect-App $t
    if (-not $c.ok) { Warn "login as $($pol.appName) in $t failed: $($c.why)"; exit 1 }
    Say "signed in as $($pol.appName) ($($c.appId)) in $t; subscriptions visible: $(@($c.subscriptions).Count)"
    foreach ($s in @($c.subscriptions)) { Say ("  {0} {1} {2}" -f $s.id, $s.state, $s.name) }
  }
  'link-tenant' {
    if (-not $Tenant) { Warn 'link-tenant needs -Tenant <tenant id or domain>'; exit 2 }
    $appId = "$($pol.appId)"
    $c = Connect-App $Tenant
    if ($c.ok) {
      # The tenant GUID (a domain may have been given): the key the estate, the WIF provider and discover use.
      $tid = @($c.subscriptions | ForEach-Object { "$($_.tenant)" } | Where-Object { $_ }) | Select-Object -First 1
      if (-not $tid) { $tid = $Tenant }
      $subs = @($c.subscriptions | Where-Object { $_.id -ne $_.tenant })
      Say "tenant $tid is linked: $($pol.appName) signs in there; subscriptions it can use: $($subs.Count)"
      if (-not $subs.Count) { Say "  lend one: az role assignment create --assignee $appId --role Owner --scope /subscriptions/<subscription id>" }
      if ($Apply) {
        $st = Read-EstateState
        if (-not $st.tenants.Contains($tid)) { $st.tenants[$tid] = [ordered]@{ home = $false; linkedAt = [DateTime]::UtcNow.ToString('o') }; Write-EstateState $st; Say "recorded $tid - 'discover -Apply' enrolls every subscription lent to the app" }
      }
      exit 0
    }
    Say "tenant $Tenant is NOT linked yet ($($c.why))."
    Say 'In that tenant (another Azure account), once:'
    Say "  1. a Global Administrator opens this link and accepts: $(Get-ConsentUrl $Tenant $appId)"
    Say "  2. for every subscription to lend (dedicated, nothing else in it): az role assignment create --assignee $appId --role Owner --scope /subscriptions/<subscription id>"
    Say "Then here: azure-estate.ps1 link-tenant -Tenant $Tenant -Apply; azure-estate.ps1 discover -Apply"
    exit 3
  }
  'status' {
    $app = Get-AppIdentity
    $u = Invoke-Az @('ad', 'user', 'show', '--id', $pol.user, '--query', '{id:id}')
    Say "user: $($pol.user) $(if ($u.ok -and $u.obj) { 'present' } else { 'MISSING' })"
    Say "app:  $($pol.appName) $(if ($app) { "appId=$($app.appId) sp=$($app.spId)" } else { 'MISSING' }) cert=$(if (Test-Path -LiteralPath $CertPath) { 'present' } else { 'MISSING' })"
  }
}
