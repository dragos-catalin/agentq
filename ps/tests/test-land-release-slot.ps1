# release-slot-at-land-queue (2026-12-25, coordinator ba444d3f; ADR 0017 addendum). A land queues for minutes to
# hours and its source slot stayed leased the whole time, though the land no longer needs it: the pre-gate ran
# before the ticket, and the in-lock gate and the merge run in the `land` slot. With landReleaseSlot.<repo> on,
# the caller's own TASK lease is released the moment the land ticket is queued - only when nothing can be lost:
# no -KeepSlot, a task lease of this session, the slot ON refs/heads/<topic>, HEAD == origin/<topic> after a
# one-ref fetch, a clean tree (untracked included). Journal: land-slot-released / land-slot-kept. A write the
# same session then tries in the released slot is refused by B1 and counted (slot-write-refused afterLandRelease).
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqrls-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'
$env:AGENTQ_SESSION = 'test-RELSLOT'
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfgOn = Join-Path $tmp 'cfg-on.json'; $cfgOff = Join-Path $tmp 'cfg-off.json'
'{"taskSlotsPerRepo":8,"taskSlotsMachine":10,"leaseDeadIdleMin":1,"leaseMaxIdleMin":60,"minFreeCommitGB":0,"pinned":{"rs":["pin-a"]},"landReleaseSlot":{"rs":true}}' | Set-Content $cfgOn
'{"taskSlotsPerRepo":8,"taskSlotsMachine":10,"leaseDeadIdleMin":1,"leaseMaxIdleMin":60,"minFreeCommitGB":0}' | Set-Content $cfgOff
$env:AGENTQ_CONFIG = $cfgOn
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AQ { $o = @(& pwsh -NoProfile -File $Aq @args 2>&1 | ForEach-Object { "$_" }); $script:code = $LASTEXITCODE; $o -join "`n" }
function GitAt([string]$r, [string[]]$a) { & git -C $r @a 2>&1 | Out-Null; if ($LASTEXITCODE) { throw "git $($a -join ' ') in $r failed" } }
function Journal { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } }) }
function LeaseFile([string]$slot) { Join-Path $env:AGENTQ_HOME "leases\rs\$slot.json" }

# One shared clone `rs` with a bare origin; every case leases its own task slot on its own topic.
$bare = Join-Path $tmp 'rs.git'; $repo = Join-Path $tmp 'rs'
git init -q --bare -b main $bare
git init -q -b main $repo
GitAt $repo @('config', 'user.email', 't@t'); GitAt $repo @('config', 'user.name', 't'); GitAt $repo @('config', 'core.autocrlf', 'false')
GitAt $repo @('remote', 'add', 'origin', $bare)
Set-Content (Join-Path $repo 'base.ts') 'base'
GitAt $repo @('add', '-A'); GitAt $repo @('commit', '-qm', 'base'); GitAt $repo @('push', '-q', '-u', 'origin', 'main')
# Lease a task slot on <topic>, commit one file there and (unless -NoPush) push the topic: the slot is then on
# refs/heads/<topic> with HEAD == origin/<topic> and a clean tree - every release condition but the config.
# One session per case: a session holds at most one task slot per repo.
function New-TopicSlot([string]$topic, [switch]$NoPush, [string]$Role = '', [string]$Slot = '') {
  $env:AGENTQ_SESSION = "test-RELSLOT-$topic"
  Push-Location $repo
  try {
    $la = @('lease', '-Purpose', "work $topic", '-Branch', $topic, '-Ref', 'origin/main', '-Json')
    if ($Role) { $la += @('-Role', $Role) }
    if ($Slot) { $la += @('-Slot', $Slot) }
    $o = AQ @la
  } finally { Pop-Location }
  $j = $null; try { $j = ($o -split "`n" | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1) | ConvertFrom-Json } catch { }
  if (-not $j -or -not $j.path) { throw "lease for $topic failed: $o" }
  $p = "$($j.path)"
  GitAt $p @('config', 'user.email', 't@t'); GitAt $p @('config', 'user.name', 't')
  Set-Content (Join-Path $p "$topic.ts") $topic
  GitAt $p @('add', '--', "$topic.ts"); GitAt $p @('commit', '-qm', "feat: $topic", '--', "$topic.ts")
  if (-not $NoPush) { GitAt $p @('push', '-q', '-u', 'origin', $topic) }
  [pscustomobject]@{ path = $p; slot = "$($j.slot)"; leaseId = "$($j.leaseId)"; sha = "$(& git -C $p rev-parse HEAD)".Trim() }
}
function Land([object]$s, [string]$topic, [string[]]$extra = @()) {
  $env:AGENTQ_SESSION = "test-RELSLOT-$topic"
  Push-Location $s.path
  try { AQ @(@('land', '-Branch', $topic, '-Onto', 'main', '-Purpose', "land $topic") + $extra) } finally { Pop-Location }
}

try {
  # ---- R1: every condition holds -> the slot is released at queue time, the land still lands ----------------
  $a = New-TopicSlot 'ta'
  $o = Land $a 'ta'
  Check 'R1 the land lands (exit 0)' ($code -eq 0 -and $o -match 'landed ta') "$code :: $o"
  Check 'R1 the source lease is released' (-not (Test-Path -LiteralPath (LeaseFile $a.slot))) "lease file still there for $($a.slot)"
  $jr = @(Journal | Where-Object { $_.event -eq 'land-slot-released' -and "$($_.slot)" -eq $a.slot })
  Check 'R1 journalled land-slot-released {slot, branch, sha, ticket}' ($jr.Count -eq 1 -and "$($jr[0].branch)" -eq 'ta' -and "$($jr[0].sha)" -eq $a.sha -and "$($jr[0].ticket)") ($jr | ConvertTo-Json -Compress)
  Check 'R1 says so in one line, with the re-lease command and the -KeepSlot stacking hint' ($o -match 'released' -and $o -match 'agentq lease' -and $o -match '-KeepSlot') $o

  # ---- R2: -KeepSlot keeps it (an agent stacking a branch in the same slot) ---------------------------------
  $b = New-TopicSlot 'tb'
  $o = Land $b 'tb' @('-KeepSlot')
  Check 'R2 -KeepSlot: the land lands' ($code -eq 0 -and $o -match 'landed tb') "$code :: $o"
  Check 'R2 -KeepSlot: the lease is kept' (Test-Path -LiteralPath (LeaseFile $b.slot))
  Check 'R2 -KeepSlot: journalled land-slot-kept with the reason' (@(Journal | Where-Object { $_.event -eq 'land-slot-kept' -and "$($_.slot)" -eq $b.slot -and "$($_.why)" -match 'KeepSlot' }).Count -eq 1)

  # ---- R3: the topic is not all on origin (a commit only in the slot) -> kept --------------------------------
  $c = New-TopicSlot 'tc' -NoPush
  Set-Content (Join-Path $c.path 'tc2.ts') 'tc2'
  GitAt $c.path @('add', '--', 'tc2.ts'); GitAt $c.path @('commit', '-qm', 'feat: tc2', '--', 'tc2.ts')
  GitAt $c.path @('push', '-q', '-u', 'origin', 'HEAD~1:refs/heads/tc')
  $o = Land $c 'tc'
  Check 'R3 HEAD ahead of origin/<topic>: the lease is kept' (Test-Path -LiteralPath (LeaseFile $c.slot)) "$code :: $o"
  Check 'R3 ... and the reason is journalled' (@(Journal | Where-Object { $_.event -eq 'land-slot-kept' -and "$($_.slot)" -eq $c.slot -and "$($_.why)" -match 'origin' }).Count -eq 1)

  # ---- R4: an untracked file in the slot -> kept ------------------------------------------------------------
  $d = New-TopicSlot 'td'
  Set-Content (Join-Path $d.path 'notes.txt') 'unsaved'
  $o = Land $d 'td'
  Check 'R4 an untracked file: the lease is kept' (Test-Path -LiteralPath (LeaseFile $d.slot)) "$code :: $o"
  Check 'R4 ... and the reason is journalled' (@(Journal | Where-Object { $_.event -eq 'land-slot-kept' -and "$($_.slot)" -eq $d.slot -and "$($_.why)" -match 'clean' }).Count -eq 1)
  Remove-Item -LiteralPath (Join-Path $d.path 'notes.txt') -Force

  # ---- R5: config off (the default) -> nothing changes, no journal line -------------------------------------
  $env:AGENTQ_CONFIG = $cfgOff
  $e = New-TopicSlot 'te'
  $o = Land $e 'te'
  Check 'R5 config off: the land lands and the lease is kept' ($code -eq 0 -and (Test-Path -LiteralPath (LeaseFile $e.slot))) "$code :: $o"
  Check 'R5 config off: no land-slot-* line at all' (@(Journal | Where-Object { $_.event -in 'land-slot-released', 'land-slot-kept' -and "$($_.slot)" -eq $e.slot }).Count -eq 0)
  $env:AGENTQ_CONFIG = $cfgOn

  # ---- R6: B1 counts a write the same session tries in the slot its land released ---------------------------
  $env:AGENTQ_SESSION = 'test-RELSLOT-ta'
  Set-Content (Join-Path $a.path 'late.ts') 'late'
  Push-Location $a.path
  try { $o = AQ commit -Purpose 'late write' -Message 'feat: late' -Paths 'late.ts' -NoPush } finally { Pop-Location }
  Check 'R6 the late write is refused by B1 (exit 3)' ($code -eq 3) "$code :: $o"
  Check 'R6 the refusal names the land release and the -KeepSlot hint' ($o -match 'released' -and $o -match '-KeepSlot') $o
  $wr = @(Journal | Where-Object { $_.event -eq 'slot-write-refused' -and "$($_.resource)" -eq "slot:rs:$($a.slot)" })
  Check 'R6 slot-write-refused carries afterLandRelease (countable)' ($wr.Count -ge 1 -and [bool]$wr[-1].afterLandRelease -and $null -ne $wr[-1].releasedMinAgo) ($wr | ConvertTo-Json -Compress)

  # ---- R7: a PINNED lease is never released, though every other condition holds -----------------------------
  $g = New-TopicSlot 'tp' -Slot 'pin-a'
  $o = Land $g 'tp'
  Check 'R7 pinned: the land lands' ($code -eq 0 -and $o -match 'landed tp') "$code :: $o"
  Check 'R7 pinned: the lease is kept' (Test-Path -LiteralPath (LeaseFile $g.slot)) "slot $($g.slot) :: $o"
  Check 'R7 pinned: journalled land-slot-kept (task leases only)' (@(Journal | Where-Object { $_.event -eq 'land-slot-kept' -and "$($_.slot)" -eq $g.slot -and "$($_.why)" -match 'task leases only' }).Count -eq 1)

  # ---- R8: a land started from a SCRATCH slot never releases it --------------------------------------------
  $h = New-TopicSlot 'tsc' -Role 'scratch'
  $o = Land $h 'tsc'
  Check 'R8 scratch: the land lands' ($code -eq 0 -and $o -match 'landed tsc') "$code :: $o"
  Check 'R8 scratch: the scratch lease is kept' ($h.slot -like 'scratch-*' -and (Test-Path -LiteralPath (LeaseFile $h.slot))) "slot $($h.slot) :: $o"
  Check 'R8 scratch: no land-slot-released for it' (@(Journal | Where-Object { $_.event -eq 'land-slot-released' -and "$($_.slot)" -eq $h.slot }).Count -eq 0)
} finally {
  Remove-Item Env:AGENTQ_HOME, Env:CODAI_WT_ROOT, Env:AGENTQ_CONFIG, Env:AGENTQ_SESSION, Env:AGENTQ_NO_SIGNAL -ErrorAction SilentlyContinue
  cmd /c rmdir /s /q "`"$tmp`"" 2>$null
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
