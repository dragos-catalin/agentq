# Suite: ps/devcloud/devcloud-autoscale.ps1 (2026-12-17) — the PURE decision helpers, extracted from
# the tool by AST (the tool itself cannot be dot-sourced: it has top-level param/exec code). Fail-closed
# on a missing or renamed function, so the suite can never pass vacuously. A second block asserts the
# tool's WIRING (journal event names + the detached demand form) so a rename of those strings is caught.
#
# Run:  pwsh -NoProfile -File ps/tests/test-devcloud-autoscale.ps1
# Non-vacuity proven 2026-12-17 by mutation: Get-WsStem's regex suffix group `(?:b)?\d+` -> `\d+`
# fails the 'codai-b1' case (see the MUTATION NOTE at the end).
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:pass++; Write-Output ("PASS  " + $name) }
  else { $script:fail++; Write-Output ("FAIL  " + $name + $(if ($detail) { '  -- ' + $detail } else { '' })) }
}
# Both layouts: the repo keeps ps\tests + ps\devcloud + ps\bin; the installed tree flattens the files
# into bin\ beside the suite (install.ps1 maps tests\X -> bin\X).
$psDir = Split-Path -Parent $PSScriptRoot
$tool = Join-Path $PSScriptRoot 'devcloud-autoscale.ps1'
if (-not (Test-Path -LiteralPath $tool)) { $tool = Join-Path $psDir 'devcloud\devcloud-autoscale.ps1' }
Check 'tool exists' (Test-Path -LiteralPath $tool) $tool
if (-not (Test-Path -LiteralPath $tool)) { exit 1 }

$errs = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($tool, [ref]$null, [ref]$errs)
Check 'tool parses' (@($errs).Count -eq 0) (@($errs | ForEach-Object { $_.Message }) -join '; ')

$want = 'Get-WsStem', 'Get-GroupMembers', 'Get-WantNodes', 'Get-NextNodeName', 'Get-MachineQuotaKey', 'Get-ZoneRegion'
$fns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $want -contains $n.Name }, $true))
Check 'all six pure functions present' ($fns.Count -eq 6) ("found: " + (@($fns | ForEach-Object Name) -join ', '))
if ($fns.Count -ne 6) { Write-Output ("pass=$pass fail=$fail"); exit 1 }

# eval ONLY the extracted function texts (no bleed from the rest of the file)
$sb = [scriptblock]::Create(("Set-StrictMode -Version 3`n" + (($fns | ForEach-Object { $_.Extent.Text }) -join "`n")))
. $sb

# --- Get-WsStem -----------------------------------------------------------------------------------
Check "stem('codai') = codai" ((Get-WsStem 'codai') -eq 'codai')
Check "stem('codai-4') = codai" ((Get-WsStem 'codai-4') -eq 'codai')
Check "stem('codai-b1') = codai" ((Get-WsStem 'codai-b1') -eq 'codai')
Check "stem('codai-b12') = codai" ((Get-WsStem 'codai-b12') -eq 'codai')
Check "stem('watch-faces') = watch-faces (a word suffix is part of the name)" ((Get-WsStem 'watch-faces') -eq 'watch-faces')
Check "stem('watch-faces-2') = watch-faces" ((Get-WsStem 'watch-faces-2') -eq 'watch-faces')
Check "stem('vitals-win-2') = vitals-win" ((Get-WsStem 'vitals-win-2') -eq 'vitals-win')
Check "stem('agentq-lx') = agentq-lx" ((Get-WsStem 'agentq-lx') -eq 'agentq-lx')

# --- Get-GroupMembers ------------------------------------------------------------------------------
$names = @('codai', 'codai-2', 'codai-3', 'codai-4', 'codai-5', 'watch-faces', 'brivio', 'agentq-lx')
$g = @(Get-GroupMembers $names 'codai')
Check 'group(codai) = 5 members, primary first' ($g.Count -eq 5 -and $g[0] -eq 'codai') ($g -join ',')
Check 'group(codai) sorted after the primary' ((@($g | Select-Object -Skip 1) -join ',') -eq 'codai-2,codai-3,codai-4,codai-5')
$g2 = @(Get-GroupMembers $names 'watch-faces')
Check 'group(watch-faces) = just itself' ($g2.Count -eq 1 -and $g2[0] -eq 'watch-faces') ($g2 -join ',')
$g3 = @(Get-GroupMembers $names 'nosuch')
Check 'unknown stem = empty' ($g3.Count -eq 0)

# --- Get-WantNodes ---------------------------------------------------------------------------------
Check 'want(0,0,6)=0' ((Get-WantNodes -depth 0 -busy 0 -cap 6) -eq 0)
Check 'want(13,2,6)=6 clamped' ((Get-WantNodes -depth 13 -busy 2 -cap 6) -eq 6)
Check 'want(2,1,6)=3' ((Get-WantNodes -depth 2 -busy 1 -cap 6) -eq 3)
Check 'want(3,1,4)=4 clamped' ((Get-WantNodes -depth 3 -busy 1 -cap 4) -eq 4)
Check 'want(-1,-1,6)=0 floor' ((Get-WantNodes -depth -1 -busy -1 -cap 6) -eq 0)
Check 'want(1,0,6)=1' ((Get-WantNodes -depth 1 -busy 0 -cap 6) -eq 1)

# --- Get-NextNodeName ------------------------------------------------------------------------------
Check "next(codai, {codai,codai-2}) = codai-b1" ((Get-NextNodeName 'codai' @('codai', 'codai-2')) -eq 'codai-b1')
Check "next(codai, {codai,codai-b1}) = codai-b2" ((Get-NextNodeName 'codai' @('codai', 'codai-b1')) -eq 'codai-b2')
Check "next(codai, {codai-b1,codai-b3}) = codai-b4" ((Get-NextNodeName 'codai' @('codai-b1', 'codai-b3')) -eq 'codai-b4')

# --- Get-MachineQuotaKey / Get-ZoneRegion (region quota pre-check, 2026-12-17) ----------------------
$k = Get-MachineQuotaKey 'n2-standard-32'
Check "quota key n2-standard-32 = N2_CPUS/32" ($k -and $k.metric -eq 'N2_CPUS' -and $k.vcpus -eq 32)
$k2 = Get-MachineQuotaKey 'c2d-standard-32'
Check "quota key c2d-standard-32 = C2D_CPUS/32" ($k2 -and $k2.metric -eq 'C2D_CPUS' -and $k2.vcpus -eq 32)
$k3 = Get-MachineQuotaKey 'c4d-highcpu-64'
Check "quota key c4d-highcpu-64 = C4D_CPUS/64" ($k3 -and $k3.metric -eq 'C4D_CPUS' -and $k3.vcpus -eq 64)
Check 'quota key of empty string = null' ($null -eq (Get-MachineQuotaKey ''))
Check 'quota key of a custom name = null' ($null -eq (Get-MachineQuotaKey 'custom-8'))
Check "region('europe-west6-a') = europe-west6" ((Get-ZoneRegion 'europe-west6-a') -eq 'europe-west6')
Check "region('us-east4-c') = us-east4" ((Get-ZoneRegion 'us-east4-c') -eq 'us-east4')
Check 'region of empty = empty' ((Get-ZoneRegion '') -eq '')

# --- wiring guards (string contracts other components read) ----------------------------------------
$txt = Get-Content -LiteralPath $tool -Raw
foreach ($ev in 'node-created', 'node-deleted', 'node-resumed', 'node-reset', 'disk-low', 'autoscale') {
  Check ("journal event '" + $ev + "' present") ($txt.Contains("event = '$ev'"))
}
Check "loadmap written" ($txt.Contains("Write-LoadMap"))
Check "loadmap read by this tool (read-modify-write, not blind overwrite)" ($txt.Contains('Read-LoadMap'))
Check "demand mode scale-up only" ($txt.Contains('$demandOnly'))
Check "config registration edit present" ($txt.Contains('Add-ConfigMember'))
Check "spawn passes the burst label" ($txt.Contains("'-ExtraLabels', `"devcloud-burst="))
Check 'spawn unions the python-uv toolchain' ($txt.Contains("'-ExtraToolchains', 'python-uv'"))
Check 'spawn pre-checks the region family quota' ($txt.Contains('$freeCpu = Get-RegionFreeCpus'))
Check 'quota-skip is named in the all-zones-failed warn' ($txt.Contains('family quota full - another stem holds it'))
# the consumer side: agentq-cloud.ps1 launches this tool DETACHED on every submit; agentq.ps1 reads
# the loadmap for placement. Both are the wiring this suite can check without running the fleet.
$cloud = Join-Path $PSScriptRoot 'agentq-cloud.ps1'
if (-not (Test-Path -LiteralPath $cloud)) { $cloud = Join-Path $psDir 'bin\agentq-cloud.ps1' }
if (Test-Path -LiteralPath $cloud) {
  $ctxt = Get-Content -LiteralPath $cloud -Raw
  Check 'agentq-cloud fires the demand tick detached' ($ctxt.Contains("-Demand', '-Apply', '-Quiet'"))
  Check 'agentq-cloud status exposes freeGB' ($ctxt.Contains('freeGB = $freeGB'))
} else { Check 'agentq-cloud.ps1 found (repo layout)' $false $cloud }
$aq = Join-Path $PSScriptRoot 'agentq.ps1'
if (-not (Test-Path -LiteralPath $aq)) { $aq = Join-Path $psDir 'bin\agentq.ps1' }
if (Test-Path -LiteralPath $aq) {
  $atxt = Get-Content -LiteralPath $aq -Raw
  Check 'agentq.ps1 placement reads the loadmap' ($atxt.Contains("autoscale\_map\loadmap.json"))
  Check 'agentq.ps1 has the cloud verb' ($atxt.Contains("-eq 'cloud'"))
  Check 'agentq.ps1 exempts cloud gates from the load hold' ($atxt.Contains('Test-CloudGateWrapper'))
} else { Check 'agentq.ps1 found (repo layout)' $false $aq }

# --- Remove-ConfigMember: a one-element cloudWorkspaces value stays a LIST (2026-12-17) ------------
# Owner-ticked ratchet: a scale-down left `cloudWorkspaces.codai = "codai"` (a scalar) and every
# consumer that WALKS the value - the cloud-land-gate auto-pick - fell back to the parked primary
# (40 of 48 gate failures that day). The fixture pins the TYPE, which is what the walkers break on;
# the pre-fix text (47d6faa^) fails the first of these checks.
$rmFns = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-ConfigMember' }, $true))
Check 'Remove-ConfigMember extracted' ($rmFns.Count -eq 1)
# Static arm (0c28748): the old `$vals[0]` collapse stays out of the source, whatever the fixture covers.
if ($rmFns.Count -eq 1) { Check 'no scalar collapse in the source (no $vals[0])' (-not ($rmFns[0].Extent.Text -match '\$vals\s*\[\s*0\s*\]')) }
if ($rmFns.Count -eq 1) {
  function Update-Config([scriptblock]$mutate, [string]$what = '') { & $mutate $script:cfgFixture | Out-Null; $true }
  $script:cfgFixture = [pscustomobject]@{
    cloudWorkspaces = [pscustomobject]@{ codai = @('codai', 'codai-b4'); brivio = @('brivio') }
    cloudRegistry   = [pscustomobject]@{
      codai      = [pscustomobject]@{ project = 'codai-training'; zone = 'europe-west2-a' }
      'codai-b4' = [pscustomobject]@{ project = 'codai-training'; zone = 'europe-west6-a' }
    }
  }
  . ([scriptblock]::Create("Set-StrictMode -Version 3`n" + $rmFns[0].Extent.Text))
  $rmOk = Remove-ConfigMember 'codai-b4'
  Check 'Remove-ConfigMember reports ok' ($rmOk -eq $true)
  $left = $script:cfgFixture.cloudWorkspaces.codai
  Check 'cloudWorkspaces.codai is still an ARRAY after the last extra member left' ($left -is [array]) ("got " + $left.GetType().Name + " = " + $left)
  Check '... holding exactly the primary' (@($left).Count -eq 1 -and @($left)[0] -eq 'codai') (@($left) -join ',')
  Check 'the removed node is gone from cloudRegistry' (-not $script:cfgFixture.cloudRegistry.PSObject.Properties['codai-b4'])
  Check 'a stem that was already single-member stays an ARRAY' ($script:cfgFixture.cloudWorkspaces.brivio -is [array] -and @($script:cfgFixture.cloudWorkspaces.brivio).Count -eq 1)
  Remove-Item function:\Update-Config -ErrorAction SilentlyContinue
}

Write-Output ("pass=$pass fail=$fail")
# MUTATION NOTE (proven 2026-12-17, not run here): changing `(?:b)?\d+` to `\d+` in Get-WsStem fails
# the "stem('codai-b1') = codai" case; changing Get-WantNodes' floor branch to `return $w` breaks the
# negative-input case. Both mutants die on a single case each, and both files are restored byte-exact.
if ($fail) { exit 1 }
exit 0
