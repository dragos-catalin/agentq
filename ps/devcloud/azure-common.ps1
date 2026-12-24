# Shared plumbing of the Azure estate tools (azure-estate.ps1, az-provision.ps1), dot-sourced by both:
# the policy (config `azureEstate`), az / ARM calls that never throw, the codwen-devcloud app identity and
# its private sign-in, and the machine state of the estate (~/.codai/coord/azure/estate.json).
# The caller defines $ConfigPath and $Json before dot-sourcing; everything here is functions + paths.
# --- policy (config `azureEstate`, defaults = the owner decisions of 2026-12-24) -------------------------
function Get-EstatePolicy([string]$path) {
  $p = [ordered]@{
    homeTenant  = '980e9d61-8481-4105-a825-98d1f1c1b8f2'
    user        = 'devcloud@programoria.com'
    userName    = 'Codwen devcloud'
    appName     = 'codwen-devcloud'
    billingScope = '/providers/Microsoft.Billing/billingAccounts/063c3d60-3cb5-5348-ce05-7f576032b96b:28aba7ab-bb8a-4f93-b3ed-45396b13b401_2019-05-31/billingProfiles/06b34ffc4b4edb13b41e72488f532f0b/invoiceSections/17e2c5e8-118e-4eee-85a0-3a188e1bf98c'
    secretProject = 'dragos-devcloud'
    userSecret  = 'azure-devcloud-user-password'
    certSecret  = 'azure-codwen-devcloud-cert'
    # GCP side of the bridge: the Azure node's managed identity is federated (no key ever leaves GCP).
    gcpProject  = 'dragos-devcloud'
    gcpProjectNumber = '296248082233'
    wifPool     = 'azure-devcloud'
    gcpServiceAccount = 'devcloud-ws@dragos-devcloud.iam.gserviceaccount.com'
    # Where the per-subscription identity lives; any region works (the identity is regional metadata only).
    coreRegion  = 'swedencentral'
    # EU regions a node may use, in preference order, and the 8-vCPU sizes that fit the 10-vCPU regional
    # quota every new subscription has (MEASURED 2026-12-24: cores 10, Dsv6/DSv4/FSv2/BS 10 each, spot 3).
    regions     = @('swedencentral', 'northeurope', 'westeurope', 'francecentral', 'germanywestcentral', 'polandcentral', 'italynorth', 'spaincentral', 'switzerlandnorth', 'norwayeast', 'uksouth')
    sizes       = @('Standard_D8s_v6', 'Standard_D8s_v4', 'Standard_F8s_v2')
    # Production subscriptions that must never be enrolled, whatever their tags say.
    exclude     = @('d9edbafd-8ac2-415f-b7af-99cd98009f26', '66943e8a-fe54-4378-a592-4e4770b4cb22', '70ddad5d-0562-466f-8105-2dfcbe00639a', 'a7458e1b-dd31-4dcf-bcca-3ffd2df52185')
    # The automation identity (an app id is a public identifier, not a secret). Known here so an unattended
    # run signs in without asking the directory first.
    appId       = '8954bccd-d417-4af7-aa8d-e98d0dcc2103'
    # devcloud@'s object id: the app grants it Owner on every home-tenant subscription it enrolls (ARM only - the
    # app has no Graph permission to look the user up).
    userObjectId = 'd8a6ed5b-0004-4f13-9d5a-6326e74a9a95'
    # Node defaults (az-provision.ps1). The bucket/turbo/versions mirror the GCE lanes' metadata.
    bucket      = 'dragos-devcloud-devcloud-jobs'
    turboApi    = 'https://turbo-cache-oouyuce4fq-lm.a.run.app'
    nodeVersion = '24.21.0'
    pnpmVersion = '12.9.1'
    idleMin     = 15
    maxHours    = 12
    image       = 'Canonical:ubuntu-24_04-lts:server:latest'
    osDiskGb    = 128
    storageSku  = 'StandardSSD_LRS'
    # runner-agent.mjs / spec-marker.mjs / workspace-startup.sh: the agentq checkout git-autosync keeps on main.
    scriptsDir  = 'E:\gh\agentq\cloud'
  }
  try {
    if ($path -and (Test-Path -LiteralPath $path)) {
      $o = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
      if ($o.PSObject.Properties['azureEstate']) {
        foreach ($q in $o.azureEstate.PSObject.Properties) { if ($p.Contains($q.Name) -and "$($q.Value)") { $p[$q.Name] = $q.Value } }
      }
    }
  } catch { [Console]::Error.WriteLine("azure-estate: config unreadable ($($_.Exception.Message)); using defaults") }
  $p
}
$pol = Get-EstatePolicy $ConfigPath
$Root = if ($env:AGENTQ_HOME) { $env:AGENTQ_HOME } else { Join-Path $HOME '.codai\coord' }
$AzHome = Join-Path $HOME '.codai\azure'
$CertPath = Join-Path $AzHome 'codwen-devcloud.pem'
$StatePath = Join-Path $Root 'azure\estate.json'
# The app signs in with its OWN az config dir, so an automated call never changes the owner's az context.
$AppCli = Join-Path $AzHome 'cli-app'

function Say([string]$s) { if (-not $Json) { [Console]::Out.WriteLine($s) } }
function Warn([string]$s) { [Console]::Error.WriteLine($s) }

# az.cmd runs `python -IBm azure.cli %*` INSIDE an `IF EXIST (...)` block, so cmd re-parses every argument
# and an unquoted `)` closes that block: a `--query` value without a space (PowerShell then passes it
# unquoted, e.g. `length(@)`) died with "... was unexpected at this time" (measured 2026-12-24). The CLI's own
# python is called directly when it is there, so arguments reach argv unchanged; az.cmd stays the fallback.
$script:AzPython = $null
function Get-AzPython {
  if ($null -ne $script:AzPython) { return $script:AzPython }
  $script:AzPython = ''
  $c = Get-Command az.cmd -ErrorAction SilentlyContinue
  if ($c) { $py = Join-Path (Split-Path $c.Source) '..\python.exe'; if (Test-Path -LiteralPath $py) { $script:AzPython = (Resolve-Path -LiteralPath $py).Path } }
  $script:AzPython
}
# Run az, return parsed JSON (or $null), never throw on a non-zero exit: callers decide. Output is kept
# off the console because some calls return secrets (a password profile, a certificate path).
function Invoke-Az([string[]]$a, [string]$configDir = '') {
  $old = $env:AZURE_CONFIG_DIR; $oldInstaller = $env:AZ_INSTALLER
  try {
    if ($configDir) { $env:AZURE_CONFIG_DIR = $configDir }
    $py = Get-AzPython
    if ($py) { $env:AZ_INSTALLER = 'MSI'; $out = & $py -IBm azure.cli @a --only-show-errors -o json 2>&1 }
    else { $out = & az @a --only-show-errors -o json 2>&1 }
    $code = $LASTEXITCODE
  } finally { if ($configDir) { $env:AZURE_CONFIG_DIR = $old }; $env:AZ_INSTALLER = $oldInstaller }
  $text = (@($out | ForEach-Object { "$_" }) -join "`n").Trim()
  $obj = $null
  if ($code -eq 0 -and $text) { try { $obj = $text | ConvertFrom-Json } catch { $obj = $null } }
  [pscustomobject]@{ ok = ($code -eq 0); code = $code; obj = $obj; text = $text }
}
function Invoke-ArmRest([string]$method, [string]$url, $body = $null, [string]$configDir = '') {
  $a = @('rest', '--method', $method, '--url', $url)
  $tmp = $null
  if ($null -ne $body) {
    $tmp = [IO.Path]::GetTempFileName()
    [IO.File]::WriteAllText($tmp, ($body | ConvertTo-Json -Depth 20 -Compress))
    $a += @('--body', "@$tmp", '--headers', 'Content-Type=application/json')
  }
  try { Invoke-Az $a $configDir } finally { if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}

function Get-AppIdentity {
  $apps = Invoke-Az @('ad', 'app', 'list', '--display-name', $pol.appName, '--query', '[].{appId:appId,id:id,audience:signInAudience}')
  $app = @(if ($apps.ok -and $apps.obj) { @($apps.obj) })
  if ($app.Count -gt 1) { throw "more than one app named '$($pol.appName)' - resolve by hand" }
  if (-not $app.Count) { return $null }
  $sp = Invoke-Az @('ad', 'sp', 'show', '--id', $app[0].appId, '--query', '{id:id}')
  [pscustomobject]@{ appId = $app[0].appId; objectId = $app[0].id; audience = $app[0].audience; spId = $(if ($sp.ok -and $sp.obj) { $sp.obj.id } else { '' }) }
}

# --- login as the app ------------------------------------------------------------------------------------
function Connect-App([string]$tenantId) {
  # The app id comes from the policy: an unattended run must not depend on the OWNER's az session (only the
  # identity verb, run by the owner, asks the directory).
  $appId = "$($pol.appId)"
  if (-not $appId) { $app = Get-AppIdentity; if (-not $app) { throw "app $($pol.appName) does not exist - run: azure-estate.ps1 identity -Apply" }; $appId = $app.appId }
  if (-not (Test-Path -LiteralPath $CertPath)) { throw "no certificate at $CertPath - run: azure-estate.ps1 identity -Apply" }
  New-Item -ItemType Directory -Force $AppCli | Out-Null
  $r = Invoke-Az @('login', '--service-principal', '--username', $appId, '--tenant', $tenantId, '--certificate', $CertPath, '--allow-no-subscriptions') $AppCli
  if (-not $r.ok) {
    # The useful line of a failed login is the AADSTS one (an unconsented tenant: AADSTS700016; an unknown one:
    # AADSTS90002); az may print a Python traceback first, whose first line says nothing.
    $lines = @($r.text -split "`n" | Where-Object { $_.Trim() })
    $why = @($lines | Where-Object { $_ -match 'AADSTS\d+' } | Select-Object -First 1)
    if (-not $why.Count) { $why = @($lines | Select-Object -Last 1) }
    return [pscustomobject]@{ ok = $false; why = "$($why[0])".Trim(); appId = $appId }
  }
  [pscustomobject]@{ ok = $true; why = ''; appId = $appId; subscriptions = @($r.obj | Where-Object { $_.id } | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name; state = $_.state; tenant = $_.tenantId } }) }
}

# --- estate state (MACHINE state, not policy: what is enrolled, its identity, its cells) ------------------
$script:State = $null
function Read-EstateState {
  $s = [ordered]@{ updatedAt = ''; tenants = [ordered]@{}; subscriptions = [ordered]@{} }
  if (Test-Path -LiteralPath $StatePath) {
    try {
      $o = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
      if ($o.tenants) { $s.tenants = $o.tenants }
      if ($o.subscriptions) { $s.subscriptions = $o.subscriptions }
      $s.updatedAt = "$($o.updatedAt)"
    } catch { Warn "azure-estate: state unreadable ($($_.Exception.Message)); starting empty" }
  }
  if (-not $s.tenants.Contains($pol.homeTenant)) { $s.tenants[$pol.homeTenant] = [ordered]@{ home = $true; linkedAt = '' } }
  $s
}
function Write-EstateState($s) {
  $s.updatedAt = [DateTime]::UtcNow.ToString('o')
  New-Item -ItemType Directory -Force (Split-Path $StatePath) | Out-Null
  $tmp = "$StatePath.tmp-$PID"
  [IO.File]::WriteAllText($tmp, ($s | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))
  [IO.File]::Move($tmp, $StatePath, $true)
}

