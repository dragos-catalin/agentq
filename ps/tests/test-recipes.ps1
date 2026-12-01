# Deterministic recipes (agentq-recipes.ps1 + the `recipe` verb). A recipe is a named, parameterised
# sequence of steps with NO model and NO tokens; this suite pins the four behaviours an agent relies on:
# validate params BEFORE any step, run steps in order, STOP on the first failure (unless continueOnError),
# and journal a per-step timing + exit. Plus the cron half (schedule --whatif) and the refusals.
#
# It uses a SYNTHETIC registry (AGENTQ_RECIPES_DIR -> a temp dir) so it never runs the real recipes
# (gate-local would run the whole gate). Pure local; still runs on an isolated AGENTQ_HOME.
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqrecipe-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ADMISSION = '1'
$env:AGENTQ_SESSION = 'test-recipes'
$rd = Join-Path $tmp 'recipes'
New-Item -ItemType Directory -Force $rd | Out-Null
$env:AGENTQ_RECIPES_DIR = $rd

# Two green steps.
[IO.File]::WriteAllText((Join-Path $rd 'ok.json'), '{ "name":"ok","description":"two green steps","steps":[{"name":"a","run":"Write-Output hi"},{"name":"b","run":"exit 0"}] }')
# Step 2 fails; step 3 must NOT run.
[IO.File]::WriteAllText((Join-Path $rd 'fail.json'), '{ "name":"fail","steps":[{"name":"a","run":"Write-Output hi"},{"name":"b","run":"exit 3"},{"name":"c","run":"Write-Output should-not-run"}] }')
# Step 1 fails but is continueOnError, so step 2 still runs and the run is GREEN.
[IO.File]::WriteAllText((Join-Path $rd 'cont.json'), '{ "name":"cont","steps":[{"name":"a","run":"exit 3","continueOnError":true},{"name":"b","run":"Write-Output ok"}] }')
# A parameter with a default, substituted into the command line.
[IO.File]::WriteAllText((Join-Path $rd 'par.json'), '{ "name":"par","params":{"Who":{"default":"world"}},"steps":[{"name":"p","run":"Write-Output hello-{Who}"}] }')
# A REQUIRED parameter (no default): run without it must refuse; schedule must refuse even the default.
[IO.File]::WriteAllText((Join-Path $rd 'req.json'), '{ "name":"req","params":{"Who":{"required":true}},"steps":[{"name":"p","run":"Write-Output hello-{Who}"}] }')

$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }
function AqRun([string[]]$a) {
  $o = @(& pwsh -NoProfile -File $Aq @a 2>&1) -join "`n"
  return [pscustomobject]@{ code = $LASTEXITCODE; out = $o }
}
try {
  # ---- 1: list --------------------------------------------------------------------------------
  $r = AqRun @('recipe', 'list')
  Check '1 list exits 0' ($r.code -eq 0) "exit=$($r.code)"
  Check '1a list names every recipe' ($r.out -match '\bok\b' -and $r.out -match '\bfail\b' -and $r.out -match '\bpar\b')
  Check '1b list prints the description' ($r.out -match 'two green steps')
  $r = AqRun @('recipe', 'list', '--json')
  $j = $null; try { $j = ($r.out | ConvertFrom-Json) } catch {}
  Check '1c list --json parses and counts recipes' ($j -and @($j.recipes).Count -eq 5) "recipes=$(@($j.recipes).Count)"

  # ---- 2: a green run -------------------------------------------------------------------------
  $r = AqRun @('recipe', 'run', 'ok')
  Check '2 run ok exits 0' ($r.code -eq 0) "exit=$($r.code)"
  Check '2a run ok reports the compact result' ($r.out -match 'recipe ok\s+OK\s+2/2 steps')

  # ---- 3: stop on first failure ---------------------------------------------------------------
  $r = AqRun @('recipe', 'run', 'fail')
  Check '3 run fail exits 1' ($r.code -eq 1) "exit=$($r.code)"
  Check '3a run fail names the failing step and its exit' ($r.out -match "FAIL at step 2/3 'b' \(exit 3\)")
  # MUTATION-proof for "stop on first failure": step c must never appear in the journal.
  $jf = Join-Path $env:AGENTQ_HOME 'journal.jsonl'
  $jlines = if (Test-Path $jf) { @(Get-Content $jf) } else { @() }
  $failSteps = @($jlines | Where-Object { $_ -match '"event":"recipe-step"' -and $_ -match '"recipe":"fail"' })
  Check '3b only the first two steps of fail ran' ($failSteps.Count -eq 2 -and -not ($failSteps -join '' -match '"step":"c"')) "steps=$($failSteps.Count)"

  # ---- 4: continueOnError ---------------------------------------------------------------------
  $r = AqRun @('recipe', 'run', 'cont')
  Check '4 continueOnError keeps the run green' ($r.code -eq 0 -and $r.out -match 'recipe cont\s+OK\s+2/2 steps') "exit=$($r.code)"

  # ---- 5: parameters --------------------------------------------------------------------------
  $r = AqRun @('recipe', 'run', 'par')
  Check '5 default param is substituted' ($r.code -eq 0)
  $r2 = AqRun @('recipe', 'run', 'par', '-Param', 'Who=Drago')
  Check '5a -Param value is substituted' ($r2.code -eq 0)
  $js = @($jlines) + @(Get-Content $jf) | Where-Object { $_ -match '"event":"recipe-step"' -and $_ -match '"recipe":"par"' }
  Check '5b the default and the given value both reached the command' (($js -join '') -match 'hello-world' -and ($js -join '') -match 'hello-Drago')

  # ---- 6: refusals (params validated BEFORE any step) -----------------------------------------
  $r = AqRun @('recipe', 'run', 'par', '-Param', 'Nope=x')
  Check '6 unknown -Param is refused with exit 2' ($r.code -eq 2 -and $r.out -match 'unknown parameter -Param Nope')
  $r = AqRun @('recipe', 'run', 'req')
  Check '6a missing required -Param is refused' ($r.code -eq 2 -and $r.out -match 'missing required -Param Who')
  $r = AqRun @('recipe', 'run', 'nosuch')
  Check '6b a missing recipe is refused' ($r.code -eq 2 -and $r.out -match "not found")
  $r = AqRun @('recipe', 'bogus')
  Check '6c an unknown subcommand is refused' ($r.code -eq 2 -and $r.out -match "unknown recipe subcommand")

  # ---- 7: schedule (the cron half) -- WhatIf so nothing is registered --------------------------
  $r = AqRun @('recipe', 'schedule', 'ok', '-Every', '15m', '--whatif')
  Check '7 schedule --whatif exits 0' ($r.code -eq 0) "exit=$($r.code)"
  Check '7a schedule builds the schtasks action' ($r.out -match 'schtasks /Create' -and $r.out -match '/MO 15' -and $r.out -match 'recipe run ok')
  Check '7b schedule routes through the hidden launcher (no console flash)' ($r.out -match 'wscript' -or $r.out -match 'hidden-run\.vbs')
  $r = AqRun @('recipe', 'schedule', 'ok', '-Every', '90s', '--whatif')
  Check '7c 90s rounds up to 2 minutes' ($r.out -match '/MO 2')
  $r = AqRun @('recipe', 'schedule', 'req', '-Every', '15m', '--whatif')
  Check '7d a required-with-no-default parameter cannot be scheduled' ($r.code -eq 2 -and $r.out -match 'cannot prompt')
  $r = AqRun @('recipe', 'schedule', 'ok')
  Check '7e schedule without -Every is refused' ($r.code -eq 2 -and $r.out -match '-Every is required')
  # unschedule of a task that does not exist is not an error (nothing to stop)
  $r = AqRun @('recipe', 'unschedule', 'ok-nonexistent')
  Check '7f unschedule of an absent task exits 0' ($r.code -eq 0) "exit=$($r.code)"

  # ---- 8: the dispatcher still lists the verb in help and exit codes ---------------------------
  $r = AqRun @('help', 'recipe')
  Check '8 help recipe exits 0 and shows usage' ($r.code -eq 0 -and $r.out -match 'usage:\s+agentq recipe' -and $r.out -match 'example: agentq recipe')

  # ---- 9: --detach launches a background job and returns at once -------------------------------
  $r = AqRun @('recipe', 'run', 'ok', '--detach')
  Check '9 --detach exits 0 and prints a job id + log path' ($r.code -eq 0 -and $r.out -match 'job\s+\d' -and $r.out -match 'log\s+\S')

  Write-Host ''
  if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
