# Report cloud queue entries no runner ever claimed.
#
#   pwsh -NoProfile -File ps/bin/cloud-queue-report.ps1 [-Bucket gs://...] [-MinAge 30] [-Json]
#
# WHY: the runner DELETES a spec the instant it claims it, so any entry still in `ws/<ws>/queue/` after
# minutes is a job no workspace took. Until 2026-12-03 that state was invisible - the client had already
# printed a job id, and job 20261126-081241-fda408 left nothing else at all, which is indistinguishable
# from a job that never existed. The client now MARKS such a spec `abandonedAt` when it gives up (the
# runner then retires it without running it), but a client killed with the terminal, or a spec an older
# client left behind, is never marked - so the queue itself has to be looked at.
#
# An unmarked entry older than -MinAge is a finding: either the client is still waiting (check its own
# log) or it died without marking. A MARKED entry older than -MinAge means no runner has been up since:
# worth knowing, because it is a job that will never run.
#
# Only the entry's AGE and its marker are judged; the classification is a pure function so
# ps/tests/test-cloud-queue-report.ps1 can drive it without a bucket.

[CmdletBinding()]
param(
  [string]$Bucket = 'gs://dragos-devcloud-devcloud-jobs',
  [int]$MinAge = 30,
  [switch]$Json,
  [switch]$SelfTest  # run the pure classifier against its fixtures and exit
)

$ErrorActionPreference = 'Stop'

function Get-QueueFinding([string]$Name, [string]$SpecJson, [datetime]$Now, [int]$MinAgeMin) {
  <#
    One queue entry -> a finding, or $null when there is nothing to report. Pure: the caller supplies the
    object name, the spec body and "now", so a test never needs GCS or a clock.
    An entry with no age in its name (a foreign object in the prefix) is reported as unreadable rather
    than silently skipped - it still occupies the queue.
  #>
  $id = [IO.Path]::GetFileNameWithoutExtension($Name)
  $m = [regex]::Match($id, '^(\d{8})-(\d{6})-([0-9a-f]{6})$')
  if (-not $m.Success) { return [pscustomobject]@{ Id = $id; AgeMin = $null; State = 'unreadable'; Why = 'the object name is not a job id' } }
  # Built field by field, as UTC: `ParseExact` with a $null format provider threw here, which made the
  # function return nothing and silently turned every case into "not a finding" (measured: the age-window
  # case PASSED for the wrong reason while the real ones failed).
  $d = $m.Groups[1].Value; $t = $m.Groups[2].Value
  $stamp = [datetime]::new([int]$d.Substring(0, 4), [int]$d.Substring(4, 2), [int]$d.Substring(6, 2),
    [int]$t.Substring(0, 2), [int]$t.Substring(2, 2), [int]$t.Substring(4, 2), [System.DateTimeKind]::Utc)
  $ageMin = [math]::Round(($Now.ToUniversalTime() - $stamp).TotalMinutes, 1)
  if ($ageMin -lt $MinAgeMin) { return $null }
  $marked = $false
  if ("$SpecJson".Trim()) { try { $marked = [bool]((ConvertFrom-Json $SpecJson).abandonedAt) } catch { $marked = $false } }
  [pscustomobject]@{ Id = $id; AgeMin = $ageMin; State = $(if ($marked) { 'abandoned-but-unretired' } else { 'unclaimed' })
    Why = $(if ($marked) { 'the client marked it; no runner has been up since to retire it' } else { 'no runner claimed it - the client may still be waiting, or it died without marking' }) }
}

if ($SelfTest) {
  # The classifier's own contract, checked without touching the network (mirrored by the test suite).
  $now = [datetime]::Parse('2026-12-03T12:00:00Z')
  $fail = 0
  $f = Get-QueueFinding 'ws/linear-a/queue/20261203-112227-b2fa34.json' '{ "id": "x" }' $now 30
  if (-not $f -or $f.State -ne 'unclaimed') { Write-Host 'FAIL unmarked => unclaimed'; $fail++ } else { Write-Host 'PASS unmarked => unclaimed' }
  $f = Get-QueueFinding 'ws/linear-a/queue/20261203-112227-b2fa34.json' '{ "abandonedAt": "2026-12-03T11:30:00Z" }' $now 30
  if (-not $f -or $f.State -ne 'abandoned-but-unretired') { Write-Host 'FAIL marked => abandoned'; $fail++ } else { Write-Host 'PASS marked => abandoned' }
  $f = Get-QueueFinding 'ws/linear-a/queue/20261203-115900-abcdef.json' '{}' $now 30
  if ($f) { Write-Host 'FAIL a young entry is not a finding'; $fail++ } else { Write-Host 'PASS a young entry is not a finding' }
  $f = Get-QueueFinding 'ws/linear-a/queue/not-a-job-id.json' '{}' $now 30
  if (-not $f -or $f.State -ne 'unreadable') { Write-Host 'FAIL a foreign object is reported'; $fail++ } else { Write-Host 'PASS a foreign object is reported' }
  if ($fail) { Write-Host "$fail FAILED"; exit 1 }
  Write-Host 'ALL OK'; exit 0
}

$gcloud = (Get-Command gcloud -ErrorAction SilentlyContinue).Source
if (-not $gcloud) { [Console]::Error.WriteLine('cloud-queue-report: gcloud not found on PATH'); exit 2 }

$now = [DateTime]::UtcNow
$entries = @()
foreach ($ws in @(& $gcloud storage ls "$Bucket/ws/" 2>$null)) {
  $name = "$ws".Trim().TrimEnd('/')
  if (-not $name) { continue }
  foreach ($o in @(& $gcloud storage ls "$name/queue/" 2>$null)) {
    $obj = "$o".Trim()
    if (-not $obj) { continue }
    $body = ''
    try { $body = ("$(& $gcloud storage cat $obj 2>$null)" -join "`n") } catch { $body = '' }
    $f = Get-QueueFinding $obj $body $now $MinAge
    if ($f) { $entries += $f }
  }
}

if ($Json) { $entries | ConvertTo-Json -Depth 4 } else {
  if (-not $entries.Count) { Write-Output "cloud queue: nothing older than $MinAge min in $Bucket" }
  else {
    Write-Output "cloud queue: $($entries.Count) entr(y/ies) older than $MinAge min in $Bucket"
    $entries | Sort-Object -Property @{Expression={$_.AgeMin}} -Descending |
      ForEach-Object { Write-Output ("  {0,-26} age {1,8} min  {2,-26} {3}" -f $_.Id, $_.AgeMin, $_.State, $_.Why) }
  }
}
exit $(if ($entries.Count) { 1 } else { 0 })
