# Suite: the Azure ephemeral estate (2026-12-24) - the PURE helpers of ps/devcloud/azure-estate.ps1,
# az-provision.ps1 and azure-common.ps1, extracted by AST (the tools have top-level param/exec code and sign in
# to Azure, so they are never run here) and evaluated alone. Fail-closed on a missing or renamed function.
# What is pinned: the cloud-init a node boots from decodes back to EXACTLY the runner files and attributes;
# the cell choice never exceeds the regional/family quota or the free public IPs (quota is never raised);
# a subscription with anything else in it is not "dedicated"; the sweep deletes only what nobody accounts
# for; the production subscriptions are excluded by default. Mutation-checked at the end.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:pass++; Write-Output ("PASS  " + $name) } else { $script:fail++; Write-Output ("FAIL  " + $name + $(if ($detail) { '  -- ' + $detail } else { '' })) }
}
# Both layouts: the repo (ps\tests + ps\devcloud) and the installed tree (everything flat in bin\).
$psDir = Split-Path -Parent $PSScriptRoot
function Find-Tool([string]$leaf) { $p = Join-Path $PSScriptRoot $leaf; if (Test-Path -LiteralPath $p) { return $p }; Join-Path $psDir "devcloud\$leaf" }
$estate = Find-Tool 'azure-estate.ps1'; $prov = Find-Tool 'az-provision.ps1'; $common = Find-Tool 'azure-common.ps1'
foreach ($p in $estate, $prov, $common) { Check "tool exists: $(Split-Path $p -Leaf)" (Test-Path -LiteralPath $p) $p }
if ($fail) { Write-Output "pass=$pass fail=$fail"; exit 1 }

function Get-Fns([string]$path, [string[]]$names) {
  $errs = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs)
  Check "parses: $(Split-Path $path -Leaf)" (@($errs).Count -eq 0) (@($errs | ForEach-Object { $_.Message }) -join '; ') | Write-Host
  $f = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name }, $true))
  Check "functions present in $(Split-Path $path -Leaf)" ($f.Count -eq $names.Count) ("found: " + (@($f | ForEach-Object Name) -join ', ')) | Write-Host
  @($f | ForEach-Object { $_.Extent.Text })
}
$texts = @()
$texts += Get-Fns $estate @('New-StrongPassword', 'Get-BillingAssignmentName', 'Get-SweepReason', 'Get-ConsentUrl', 'Get-WifProviderId', 'Get-WifAudience', 'Get-WifMember', 'Get-ForeignResources', 'Select-RegionCell', 'Get-PublicIpFree')
$texts += Get-Fns $prov @('ConvertTo-GzB64', 'New-NodeCloudInit', 'Select-NodeCell')
$texts += Get-Fns $common @('Get-EstatePolicy')
if ($fail) { Write-Output "pass=$pass fail=$fail"; exit 1 }
. ([scriptblock]::Create("Set-StrictMode -Version 3`n" + ($texts -join "`n")))
$pol = Get-EstatePolicy (Join-Path $PSScriptRoot 'no-such-config.json')

# --- policy defaults: the owner decisions of 2026-12-24 ---
foreach ($prod in 'd9edbafd-8ac2-415f-b7af-99cd98009f26', '66943e8a-fe54-4378-a592-4e4770b4cb22', '70ddad5d-0562-466f-8105-2dfcbe00639a', 'a7458e1b-dd31-4dcf-bcca-3ffd2df52185') {
  Check "policy excludes production subscription $($prod.Substring(0, 8))" (@($pol.exclude) -contains $prod)
}
Check 'policy: the app id is known without asking the directory' ("$($pol.appId)" -match '^[0-9a-f-]{36}$') "$($pol.appId)"
Check 'policy: the runner files come from the agentq checkout on main' ("$($pol.scriptsDir)" -like '*\agentq\cloud')
Check 'policy: a node lives at most 12 h by default' ([double]$pol.maxHours -eq 12)

# --- identity helpers ---
$pw = New-StrongPassword 40
Check 'password: 40 chars' ($pw.Length -eq 40)
Check 'password: every Entra class present' ($pw -cmatch '[A-Z]' -and $pw -cmatch '[a-z]' -and $pw -match '[0-9]' -and $pw -match '[^A-Za-z0-9]')
Check 'password: two draws differ (CSPRNG)' ((New-StrongPassword 40) -ne $pw)
Check 'billing assignment name = <role>_<principal>, lowercase' ((Get-BillingAssignmentName 'ABC-1' 'DEF-2') -eq 'abc-1_def-2')
Check 'consent url names the tenant and the app' ((Get-ConsentUrl 't-1' 'app-1') -eq 'https://login.microsoftonline.com/t-1/adminconsent?client_id=app-1')
Check 'WIF provider id: one per tenant, t-<first 8>' ((Get-WifProviderId '980E9D61-8481-4105-a825-98d1f1c1b8f2') -eq 't-980e9d61')
Check 'WIF audience names the pool and the tenant provider' ((Get-WifAudience '980e9d61-8481') -eq "//iam.googleapis.com/projects/$($pol.gcpProjectNumber)/locations/global/workloadIdentityPools/$($pol.wifPool)/providers/t-980e9d61")
Check 'WIF member is the managed identity object id' ((Get-WifMember 'oid-1') -like '*/subject/oid-1')

# --- dedicated-subscription gate ---
$res = @([pscustomobject]@{ resourceGroup = 'rg-devcloud-core' }, [pscustomobject]@{ resourceGroup = 'dc-agentq-lx-b1' }, [pscustomobject]@{ resourceGroup = 'NetworkWatcherRG' })
Check 'dedicated: our own groups are not foreign' (@(Get-ForeignResources $res).Count -eq 0)
Check 'dedicated: anything else is foreign' (@(Get-ForeignResources (@($res) + [pscustomobject]@{ resourceGroup = 'rg-kodwen-ai-frc' })).Count -eq 1)

# --- cells: never beyond the regional total, the family, or the free public IPs ---
function U([string]$n, [double]$limit, [double]$cur) { [pscustomobject]@{ name = [pscustomobject]@{ value = $n }; limit = $limit; currentValue = $cur } }
function Sku([string]$n, [string]$fam, [int]$vcpu, [bool]$blocked = $false) { [pscustomobject]@{ name = $n; family = $fam; capabilities = @([pscustomobject]@{ name = 'vCPUs'; value = "$vcpu" }); restrictions = @($(if ($blocked) { [pscustomobject]@{ type = 'Location'; reasonCode = 'NotAvailableForSubscription' } })) } }
$skus = @((Sku 'Standard_D8s_v6' 'standardDSv6Family' 8), (Sku 'Standard_D8s_v4' 'standardDSv4Family' 8))
$pref = @('Standard_D8s_v6', 'Standard_D8s_v4')
$c = Select-RegionCell 'swedencentral' @((U 'cores' 10 0), (U 'standardDSv6Family' 10 0), (U 'lowPriorityCores' 3 0)) $skus $pref 20
Check 'cell: 10 free cores, 8-vCPU size = one slot' ($c -and $c.slots -eq 1 -and $c.size -eq 'Standard_D8s_v6') "$($c | ConvertTo-Json -Compress)"
Check 'cell: the regional total binds even when the family has room' ($null -eq (Select-RegionCell 'x' @((U 'cores' 10 4), (U 'standardDSv6Family' 100 0), (U 'standardDSv4Family' 100 0)) $skus $pref 20))
$c2 = Select-RegionCell 'x' @((U 'cores' 20 0), (U 'standardDSv6Family' 10 6), (U 'standardDSv4Family' 10 0)) $skus $pref 20
Check 'cell: a full family falls through to the next preferred size' ($c2 -and $c2.size -eq 'Standard_D8s_v4') "$($c2.size)"
Check 'cell: no free public IP = no slot' ($null -eq (Select-RegionCell 'x' @((U 'cores' 10 0), (U 'standardDSv6Family' 10 0)) $skus $pref 0))
Check 'cell: a size the subscription may not deploy is skipped' ($null -eq (Select-RegionCell 'x' @((U 'cores' 10 0), (U 'standardDSv6Family' 10 0)) @((Sku 'Standard_D8s_v6' 'standardDSv6Family' 8 $true)) @('Standard_D8s_v6') 20))
Check 'public IPs: Standard SKU usage preferred' ((Get-PublicIpFree @((U 'PublicIPAddresses' 50 0), (U 'StandardSkuPublicIpAddresses' 20 3))) -eq 17)
Check 'public IPs: unknown = null (not measured, never 0)' ($null -eq (Get-PublicIpFree @()))

# --- the node's cloud-init: decodes back to EXACTLY what was sent ---
$attrs = [ordered]@{ 'devcloud-provider' = 'azure'; 'devcloud-ws' = 'agentq-lx-b1'; 'devcloud-clean-keep' = ''; 'devcloud-gcp-audience' = '//iam.googleapis.com/projects/1/x y:z "q"' }
$runner = [Text.Encoding]::UTF8.GetBytes(('// runner ' + ('x' * 5000) + "`nconsole.log('ș ț ă');`n"))
$files = @([pscustomobject]@{ path = '/etc/devcloud/attrs/runner-agent'; bytes = $runner; mode = '0644' }, [pscustomobject]@{ path = '/opt/devcloud/workspace-startup.sh'; bytes = [Text.Encoding]::UTF8.GetBytes("#!/usr/bin/env bash`necho ok`n"); mode = '0755' })
$ci = New-NodeCloudInit $attrs $files
Check 'cloud-init starts with #cloud-config' ($ci.StartsWith('#cloud-config'))
Check 'cloud-init runs the bootstrap once' ($ci.Contains('- [ bash, /opt/devcloud/workspace-startup.sh ]'))
function Get-Entry([string]$yaml, [string]$path) {
  $m = [regex]::Match($yaml, "(?m)^- path: $([regex]::Escape($path))\r?\n  encoding: (?<enc>\S+)\r?\n  content: (?<c>\S*)\r?\n  permissions: '(?<p>\d+)'")
  if (-not $m.Success) { return $null }
  [pscustomobject]@{ enc = $m.Groups['enc'].Value; content = $m.Groups['c'].Value; perm = $m.Groups['p'].Value }
}
function Expand-GzB64([string]$s) { $in = [IO.MemoryStream]::new([Convert]::FromBase64String($s)); $gz = [IO.Compression.GZipStream]::new($in, [IO.Compression.CompressionMode]::Decompress); $out = [IO.MemoryStream]::new(); $gz.CopyTo($out); $gz.Dispose(); $out.ToArray() }
$ok = $true
foreach ($k in $attrs.Keys) { $e = Get-Entry $ci "/etc/devcloud/attrs/$k"; if (-not $e -or $e.enc -ne 'b64' -or [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($e.content)) -ne "$($attrs[$k])") { $ok = $false; Write-Output "  attr $k wrong" } }
Check 'every attribute decodes to its exact value (quotes, spaces, empty)' $ok
$er = Get-Entry $ci '/etc/devcloud/attrs/runner-agent'
Check 'the runner travels gz+b64 and decodes byte-exact' ($er -and $er.enc -eq 'gz+b64' -and [Convert]::ToBase64String((Expand-GzB64 $er.content)) -eq [Convert]::ToBase64String($runner))
Check 'the bootstrap is executable' ((Get-Entry $ci '/opt/devcloud/workspace-startup.sh').perm -eq '0755')
Check 'compression pays: the runner entry is smaller than its source' ($er.content.Length -lt $runner.Length)

# --- the node cell choice: enrolled + Enabled only, after the nodes already standing ---
$st = @{ subscriptions = [ordered]@{
    'sub-a' = [pscustomobject]@{ state = 'Enabled'; tenant = 't1'; cells = @([pscustomobject]@{ region = 'swedencentral'; size = 'Standard_D8s_v6'; slots = 1; vcpus = 8; family = 'f' }, [pscustomobject]@{ region = 'westeurope'; size = 'Standard_D8s_v6'; slots = 1; vcpus = 8; family = 'f' }) }
    'sub-b' = [pscustomobject]@{ state = 'Disabled'; tenant = 't1'; cells = @([pscustomobject]@{ region = 'uksouth'; size = 'Standard_D8s_v6'; slots = 1; vcpus = 8; family = 'f' }) } } }
$n1 = Select-NodeCell $st @{} '' ''
Check 'node cell: the first free cell' ($n1 -and $n1.subscription -eq 'sub-a' -and $n1.region -eq 'swedencentral')
$n2 = Select-NodeCell $st @{ 'sub-a|swedencentral' = 1 } '' ''
Check 'node cell: a cell already holding a node is skipped' ($n2 -and $n2.region -eq 'westeurope') "$($n2.region)"
Check 'node cell: everything full = none (quota is never raised)' ($null -eq (Select-NodeCell $st @{ 'sub-a|swedencentral' = 1; 'sub-a|westeurope' = 1 } '' ''))
Check 'node cell: a Disabled subscription is never used' ($null -eq (Select-NodeCell $st @{} 'sub-b' ''))
Check 'node cell: a region filter is honoured' ((Select-NodeCell $st @{} '' 'westeurope').region -eq 'westeurope')

# --- sweep: delete only what nobody accounts for ---
$now = [DateTime]::Parse('2026-12-24T12:00:00Z').ToUniversalTime()
function Tags([double]$ageMin, [string]$maxH = '12') { [pscustomobject]@{ 'devcloud-created' = $now.AddMinutes(-$ageMin).ToString('yyyy-MM-ddTHH:mmZ'); 'devcloud-max-hours' = $maxH } }
$reg = @{ 'agentq-lx-b1' = [pscustomobject]@{ provider = 'azure'; project = 'sub-a' }; 'codai-b2' = [pscustomobject]@{ project = 'dragos-devcloud' } }
Check 'sweep: a registered young node stays' ($null -eq (Get-SweepReason 'dc-agentq-lx-b1' (Tags 60) $reg 'sub-a' $now))
Check 'sweep: a registered node past max-hours + 2 h goes' ([bool](Get-SweepReason 'dc-agentq-lx-b1' (Tags (15 * 60)) $reg 'sub-a' $now))
Check 'sweep: the node''s own max-hours tag is the clock' ($null -eq (Get-SweepReason 'dc-agentq-lx-b1' (Tags (15 * 60) '24') $reg 'sub-a' $now))
Check 'sweep: an unregistered group older than 30 min goes' ([bool](Get-SweepReason 'dc-ghost' (Tags 45) $reg 'sub-a' $now))
Check 'sweep: an unregistered group being created (10 min) stays' ($null -eq (Get-SweepReason 'dc-ghost' (Tags 10) $reg 'sub-a' $now))
Check 'sweep: registered in ANOTHER subscription = not ours here' ([bool](Get-SweepReason 'dc-agentq-lx-b1' (Tags 45) $reg 'sub-z' $now))
Check 'sweep: a GCE name is not an Azure registration' ([bool](Get-SweepReason 'dc-codai-b2' (Tags 45) $reg 'sub-a' $now))
Check 'sweep: only dc-* groups are ever considered' ($null -eq (Get-SweepReason 'rg-devcloud-core' (Tags 9999) $reg 'sub-a' $now))
Check 'sweep: no tags at all = unregistered orphan goes, registered stays' ([bool](Get-SweepReason 'dc-ghost' $null $reg 'sub-a' $now) -and $null -eq (Get-SweepReason 'dc-agentq-lx-b1' $null $reg 'sub-a' $now))

# --- wiring the pure extract cannot see ---
$estTxt = Get-Content -LiteralPath $estate -Raw
$comTxt = Get-Content -LiteralPath $common -Raw
Check 'discover enrolls a subscription in the tenant it was found in (a lent one is invisible to the owner)' ($estTxt.Contains('$r = Invoke-Enroll $s.id $t') -and $estTxt.Contains('$tenantId = $(if ($tenantHint) { $tenantHint } else { $Tenant })'))
Check 'tick = discover + sweep under one lock, and it is a verb' ($estTxt.Contains("'tick' {") -and $estTxt -match "ValidateSet\([^)]*'tick'" -and $estTxt.Contains('$null = Invoke-Discover') -and $estTxt.Contains('[IO.FileShare]::None'))
Check 'sweep deletes nothing when the registry is unreadable' ($estTxt.Contains('nothing deleted"; return $null'))
Check 'az runs through the CLI''s python, never re-parsed by cmd (az.cmd closed its IF block on a bare ")")' ($comTxt.Contains('& $py -IBm azure.cli @a') -and $estTxt.Contains('& $py -IBm azure.cli @x'))

# --- mutation: the assertions must be able to FAIL ---
$sweepTxt = @($texts | Where-Object { $_ -match '^function Get-SweepReason' })[0]
$m1 = $sweepTxt.Replace('($maxH + 2)', '($maxH + 200)')
Check 'mutation 1 changed the text' ($m1 -ne $sweepTxt)
. ([scriptblock]::Create($m1))
Check 'mutant 1 caught (an old registered node survives the sweep)' ($null -eq (Get-SweepReason 'dc-agentq-lx-b1' (Tags (15 * 60)) $reg 'sub-a' $now))
. ([scriptblock]::Create($sweepTxt))
$cellTxt = @($texts | Where-Object { $_ -match '^function Select-RegionCell' })[0]
$m2 = $cellTxt.Replace('[math]::Min($cores, $famFree)', '$famFree')
Check 'mutation 2 changed the text' ($m2 -ne $cellTxt)
. ([scriptblock]::Create($m2))
Check 'mutant 2 caught (the regional total no longer binds)' ($null -ne (Select-RegionCell 'x' @((U 'cores' 10 4), (U 'standardDSv6Family' 100 0), (U 'standardDSv4Family' 100 0)) $skus $pref 20))
. ([scriptblock]::Create($cellTxt))

Write-Output ("pass=$pass fail=$fail")
if ($fail) { exit 1 }
exit 0
