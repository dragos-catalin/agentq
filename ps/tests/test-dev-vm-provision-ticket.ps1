# dev-vm-provision.ps1 ticket gate: the cost-ticket file must be read the same way in every shape it
# is written in. Measured 2026-12-21: the machine file is a ROOT ARRAY, and the old expression
# `if ($t.approvals)` member-enumerated it into one $null per entry (truthy), so four real tickets were
# read as four empty ones and the gate never saw a live entry. This suite evaluates the script's OWN two
# lines ($entries and $live) on synthetic ticket JSON - the real machine file is never read and gcloud
# is never called - and keeps the pre-fix expression as a mutation control, so the suite is known to
# tell the two apart.
[CmdletBinding()]
param([string]$Provision)

# Resolved in the BODY, not in the param default (Windows PowerShell 5.1 leaves $PSScriptRoot empty there).
# Checkout layout first (ps/tests next to ps/devcloud), then the installed layout, where the suite and the
# script are siblings in <bin> - the same place devcloud-autoscale.ps1 looks for it ($PSScriptRoot).
if (-not $Provision) {
  $Provision = Join-Path (Split-Path -Parent $PSScriptRoot) 'devcloud\dev-vm-provision.ps1'
  if (-not (Test-Path -LiteralPath $Provision)) { $Provision = Join-Path $PSScriptRoot 'dev-vm-provision.ps1' }
}
$ErrorActionPreference = 'Stop'
$Provision = (Resolve-Path $Provision).Path
$pass = 0; $fail = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { $script:pass++; Write-Host ('PASS ' + $n) } else { $script:fail++; Write-Host ('FAIL ' + $n + ' ' + $d) } }

$src = @(Get-Content -LiteralPath $Provision)
$entriesLine = @($src | Where-Object { $_ -match '^\$entries = ' })
$liveLine = @($src | Where-Object { $_ -match '^\$live = ' })
Check 'script has exactly one $entries line' ($entriesLine.Count -eq 1) ('found=' + $entriesLine.Count)
Check 'script has exactly one $live line' ($liveLine.Count -eq 1) ('found=' + $liveLine.Count)
if ($fail) { Write-Host ('PASS ' + $pass + ' FAIL ' + $fail); exit 1 }

# The gate must sit BEFORE the create: ticket lines first, then the refusal, then the only create call.
$iLive = [array]::IndexOf($src, $liveLine[0])
$iRefuse = -1; $iCreate = -1
for ($i = 0; $i -lt $src.Count; $i++) {
  if ($iRefuse -lt 0 -and $src[$i] -match '^if \(-not \$live\.Count\) .*throw ') { $iRefuse = $i }
  if ($iCreate -lt 0 -and $src[$i] -match '^& gcloud compute instances create ') { $iCreate = $i }
}
Check 'no live entry is refused with a throw' ($iRefuse -gt $iLive) ('live=' + $iLive + ' refuse=' + $iRefuse)
Check 'the create call comes after the ticket refusal' ($iCreate -gt $iRefuse -and $iRefuse -ge 0) ('refuse=' + $iRefuse + ' create=' + $iCreate)

function LiveCount([string]$json, [string]$entriesExpr) {
  $t = $json | ConvertFrom-Json
  $entries = $null; $live = $null
  . ([scriptblock]::Create($entriesExpr + '; ' + $liveLine[0]))
  return @($live).Count
}

$fu = [datetime]::UtcNow.AddDays(2).ToString('yyyy-MM-ddTHH:mm:ssZ')
$pa = [datetime]::UtcNow.AddDays(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')
$L = [ordered]@{ resource = 'a'; not_after = $fu }
$X = [ordered]@{ resource = 'b'; not_after = $pa }
$rootTwo = ConvertTo-Json -InputObject @($L, $X) -Compress -Depth 4
$rootFour = ConvertTo-Json -InputObject @($L, $X, $L, $X) -Compress -Depth 4
$cases = @(
  @('root array, 1 live + 1 expired', $rootTwo, 1),
  @('root array, 4 entries, 2 live', $rootFour, 2),
  @('root array, single live entry', (ConvertTo-Json -InputObject @(, $L) -Compress -Depth 4), 1),
  @('root array, all expired', (ConvertTo-Json -InputObject @($X, $X) -Compress -Depth 4), 0),
  @('approvals object, 1 live + 1 expired', (ConvertTo-Json -InputObject @{ approvals = @($L, $X) } -Compress -Depth 4), 1),
  @('approvals object, all expired', (ConvertTo-Json -InputObject @{ approvals = @($X, $X) } -Compress -Depth 4), 0),
  @('approvals object, empty list', (ConvertTo-Json -InputObject @{ approvals = @() } -Compress -Depth 4), 0),
  @('single object, live', (ConvertTo-Json -InputObject $L -Compress -Depth 4), 1),
  @('single object, expired', (ConvertTo-Json -InputObject $X -Compress -Depth 4), 0)
)
foreach ($c in $cases) {
  $got = 'threw'
  try { $got = [string](LiveCount ([string]$c[1]) $entriesLine[0]) } catch { $got = 'threw: ' + $_.Exception.Message }
  Check ('live entries: ' + $c[0]) ($got -eq [string]$c[2]) ('expected=' + $c[2] + ' got=' + $got)
}

# Mutation control: the expression that shipped before 2026-12-21 must FAIL the root-array cases here.
# If it ever passes, this suite no longer distinguishes the defect from the fix.
$preFix = '$entries = if ($t.approvals) { @($t.approvals) } elseif ($t -is [array]) { @($t) } else { @($t) }'
Check 'the script no longer carries the pre-fix expression' ($entriesLine[0].Trim() -ne $preFix)
$m2 = 'threw'; $m4 = 'threw'
try { $m2 = [string](LiveCount $rootTwo $preFix) } catch { }
try { $m4 = [string](LiveCount $rootFour $preFix) } catch { }
Check 'mutation control: pre-fix expression sees 0 live in a root array with 1 live' ($m2 -eq '0') ('got=' + $m2)
Check 'mutation control: pre-fix expression sees 0 live in a root array with 2 live' ($m4 -eq '0') ('got=' + $m4)

# SELF-SUSPEND BINDING (measured 2026-12-21 on ws-adonivo): a clone had no devcloudSelfSuspend binding on
# its instance policy, so the runner's idle suspend was refused and the VM kept running. The script must
# grant the role AFTER the create, read the policy back, and end with a throw when the binding is absent.
# Same method as above: the script's OWN two lines are evaluated on synthetic policy JSON; gcloud is never called.
$iGrant = -1; $iFinal = -1
for ($i = 0; $i -lt $src.Count; $i++) {
  if ($iGrant -lt 0 -and $src[$i] -match '^\s*& gcloud compute instances add-iam-policy-binding \$newVm .*--role \$selfSuspendRole') { $iGrant = $i }
  if ($src[$i] -match '^if \(-not \$selfSuspendOk\) \{ throw ') { $iFinal = $i }
}
$lastCode = -1
for ($i = $src.Count - 1; $i -ge 0; $i--) { if ($src[$i].Trim()) { $lastCode = $i; break } }
Check 'the self-suspend role is granted after the create call' ($iGrant -gt $iCreate -and $iCreate -ge 0) ('create=' + $iCreate + ' grant=' + $iGrant)
Check 'a missing self-suspend binding ends the script with a throw (last line)' ($iFinal -gt $iGrant -and $iFinal -eq $lastCode) ('grant=' + $iGrant + ' throw=' + $iFinal + ' last=' + $lastCode)
$bindLine = @($src | Where-Object { $_ -match '^\s+\$polBindings = ' })
$okLine = @($src | Where-Object { $_ -match '^\s+\$selfSuspendOk = \(' })
Check 'script has exactly one $polBindings line and one $selfSuspendOk verdict line' ($bindLine.Count -eq 1 -and $okLine.Count -eq 1) ('bindings=' + $bindLine.Count + ' verdict=' + $okLine.Count)
if ($bindLine.Count -eq 1 -and $okLine.Count -eq 1) {
  function BindingOk([string]$json) {
    $selfSuspendRole = 'projects/p/roles/devcloudSelfSuspend'
    $selfSuspendMember = 'serviceAccount:vm@p.iam.gserviceaccount.com'
    $pol = if ($json) { $json | ConvertFrom-Json } else { $null }
    $polBindings = $null; $selfSuspendOk = $null
    . ([scriptblock]::Create($bindLine[0] + '; ' + $okLine[0]))
    return [string]$selfSuspendOk
  }
  $polCases = @(
    @('policy with the role and the member', '{"bindings":[{"role":"projects/p/roles/devcloudSelfSuspend","members":["serviceAccount:vm@p.iam.gserviceaccount.com"]}],"etag":"x"}', 'True'),
    @('policy with the role among other bindings', '{"bindings":[{"role":"roles/viewer","members":["user:a@b.c"]},{"role":"projects/p/roles/devcloudSelfSuspend","members":["user:a@b.c","serviceAccount:vm@p.iam.gserviceaccount.com"]}]}', 'True'),
    @('empty policy (etag only) - what ws-adonivo had', '{"etag":"ACAB"}', 'False'),
    @('the role bound to another member', '{"bindings":[{"role":"projects/p/roles/devcloudSelfSuspend","members":["serviceAccount:other@p.iam.gserviceaccount.com"]}]}', 'False'),
    @('another role bound to the member', '{"bindings":[{"role":"roles/viewer","members":["serviceAccount:vm@p.iam.gserviceaccount.com"]}]}', 'False'),
    @('policy could not be read', '', 'False')
  )
  foreach ($c in $polCases) {
    $got = 'threw'
    try { $got = BindingOk ([string]$c[1]) } catch { $got = 'threw: ' + $_.Exception.Message }
    Check ('self-suspend verdict: ' + $c[0]) ($got -eq [string]$c[2]) ('expected=' + $c[2] + ' got=' + $got)
  }
}

# CREATE ARGUMENTS (2026-12-24). Measured 2026-12-23: every spawn that unioned python-uv into a copied
# `devcloud-toolchains=android-jdk21` died with "argument --metadata: Bad syntax for dict arg: [python-uv]"
# (gcloud splits dict flags on ','). The script's OWN Join-GcloudDict / Merge-Labels are extracted by AST and
# run on synthetic pairs; gcloud is never called.
$errsA = $null
$astP = [System.Management.Automation.Language.Parser]::ParseFile($Provision, [ref]$null, [ref]$errsA)
$pf = @($astP.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Join-GcloudDict', 'Merge-Labels' }, $true))
Check 'Join-GcloudDict and Merge-Labels present' ($pf.Count -eq 2) ('found=' + (@($pf | ForEach-Object Name) -join ','))
if ($pf.Count -eq 2) {
  . ([scriptblock]::Create((@($pf | ForEach-Object { $_.Extent.Text }) -join "`n")))
  $plain = Join-GcloudDict @('devcloud-ws=codai-b2', 'node-version=24.21.0')
  Check 'dict without commas stays comma-joined' ($plain -eq 'devcloud-ws=codai-b2,node-version=24.21.0') $plain
  $esc = Join-GcloudDict @('devcloud-ws=codai-b2', 'devcloud-toolchains=android-jdk21,python-uv', 'devcloud-turbo-api=https://t.example')
  Check 'a comma inside a value switches to the ^D^ form' ($esc -match '^\^(.)\^') $esc
  $d = if ($esc -match '^\^(.)\^') { $Matches[1] } else { '' }
  $back = @(($esc -replace '^\^.\^', '') -split [regex]::Escape($d))
  Check 'the ^D^ form splits back into the exact pairs' ($back.Count -eq 3 -and $back[1] -eq 'devcloud-toolchains=android-jdk21,python-uv') ($back -join ' | ')
  Check 'the chosen delimiter occurs in no value' ($d -and -not ('devcloud-toolchains=android-jdk21,python-uv' + 'devcloud-turbo-api=https://t.example').Contains($d))
  $copied = [pscustomobject]@{ app = 'devcloud'; 'devcloud-burst' = 'codai'; os = 'linux'; reaper = 'keep'; ws = 'codai' }
  $lb = @(Merge-Labels $copied 'devcloud-burst=,kind=runner' 'brivio')
  Check 'labels: an empty value removes a copied label (devcloud-burst)' (-not ($lb | Where-Object { $_ -like 'devcloud-burst=*' })) ($lb -join ',')
  Check 'labels: ws is rewritten to the clone name' (@($lb | Where-Object { $_ -eq 'ws=brivio' }).Count -eq 1 -and -not ($lb | Where-Object { $_ -eq 'ws=codai' })) ($lb -join ',')
  Check 'labels: an extra label is added once' (@($lb | Where-Object { $_ -eq 'kind=runner' }).Count -eq 1) ($lb -join ',')
  $lb2 = @(Merge-Labels $copied 'devcloud-burst=brivio' 'brivio-b1')
  Check 'labels: an extra label overrides the copied value, never duplicates the key' (@($lb2 | Where-Object { $_ -like 'devcloud-burst=*' }).Count -eq 1 -and ($lb2 -contains 'devcloud-burst=brivio')) ($lb2 -join ',')
}
Check 'the -Toolchains override is gated on PSBoundParameters (a [string] param turns $null into '''')' (@($src | Where-Object { $_ -match '^\$setToolchains = \$PSBoundParameters\.ContainsKey\(''Toolchains''\)' }).Count -eq 1 -and @($src | Where-Object { $_ -match 'devcloud-toolchains'' -and \$null -ne \$Toolchains' }).Count -eq 0)
$iBranchEnd = -1; $iOverride = -1
for ($i = 0; $i -lt $src.Count; $i++) {
  if ($src[$i] -match '^if \(\$BootDiskType\) \{ \$bootTypeArg = ') { $iOverride = $i }
  if ($iBranchEnd -lt 0 -and $src[$i] -match '^if \(\$BootImage\) ') { $iBranchEnd = $i }
}
Check '-BootDiskType applies at top level, after the image branch (it was ignored whenever -BootImage was set)' ($iOverride -gt $iBranchEnd -and $iBranchEnd -ge 0) ('image-branch=' + $iBranchEnd + ' override=' + $iOverride)
$postCreate = @($src | Select-Object -Skip ($iCreate + 1) | Where-Object { $_ -match 'gcloud compute instances' -and $_ -match '--project' })
Check 'every post-create gcloud call targets the TARGET project ($tp)' ($postCreate.Count -ge 5 -and @($postCreate | Where-Object { $_ -notmatch '--project[ =]\$tp' }).Count -eq 0) ('calls=' + $postCreate.Count + ' off-target=' + (@($postCreate | Where-Object { $_ -notmatch '--project[ =]\$tp' }) -join ' || '))

# FIRST BOOT (2026-12-24). gcloud keeps only the LAST of a repeated --metadata-from-file flag, so the create
# dropped runner-agent and the script used to `reset` the VM mid-first-boot to re-run the bootstrap. That reset
# left ws-frontiers with 0-byte ssh host keys and a `dev` user without /home/dev (no runner, ever). The create
# must carry the file-backed keys in ONE joined flag, and a late add-metadata restarts with stop + start.
$mffCreate = @($src | Where-Object { $_ -match '\$argv \+= "--metadata-from-file=' })
Check 'the create passes every file-backed key in ONE joined --metadata-from-file flag' ($mffCreate.Count -eq 1 -and $mffCreate[0] -match 'Join-GcloudDict \$metaFiles' -and $mffCreate[0] -notmatch 'foreach') ($mffCreate -join ' || ')
Check 'no hard reset: `gcloud compute instances reset` is never called' (@($src | Where-Object { $_ -match '^\s*&?\s*gcloud compute instances reset\b' }).Count -eq 0)
$iAdd = -1; $iStop = -1; $iStart = -1
for ($i = 0; $i -lt $src.Count; $i++) {
  if ($iAdd -lt 0 -and $src[$i] -match '^\s*& gcloud compute instances add-metadata \$newVm') { $iAdd = $i }
  if ($src[$i] -match '^\s*& gcloud compute instances stop \$newVm --project \$tp') { $iStop = $i }
  if ($src[$i] -match '^\s*& gcloud compute instances start \$newVm --project \$tp') { $iStart = $i }
}
Check 'a late add-metadata is followed by a clean restart: stop, then start' ($iAdd -gt $iCreate -and $iStop -gt $iAdd -and $iStart -gt $iStop) ('create=' + $iCreate + ' add=' + $iAdd + ' stop=' + $iStop + ' start=' + $iStart)

Write-Host ('PASS ' + $pass + ' FAIL ' + $fail)
if ($fail) { exit 1 } else { exit 0 }
