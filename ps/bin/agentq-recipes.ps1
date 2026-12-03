# agentq-recipes.ps1 - DETERMINISTIC recipes: a named, parameterised automation, with NO model and NO
# tokens. A recipe is a JSON file under recipes/ that names a sequence of STEPS; each step is a shell
# command or an `agentq` verb. `agentq recipe run <name> [-Param k=v ...]` runs them in order, journals
# per-step timings + exit codes, stops on the first failure unless the step says continueOnError, and
# prints a compact result.
#
#   agentq recipe list                                  the recipes on this machine
#   agentq recipe run gate-local                         run one, in the foreground
#   agentq recipe run perf-report -Param Since=48h       with a parameter
#   agentq recipe run doctor --detach                    fire-and-forget; prints the job id + log path
#   agentq recipe schedule doctor -Every 15m             run it on Windows Task Scheduler
#   agentq recipe unschedule doctor                      stop running it on a schedule
#
# WHY NO MODEL: a recipe is the "bots" half of the coordination bus - repeatable background work that
# must give the SAME answer every time. There is no prompt, no provider, no spend: a step either exits 0
# or it does not, and that is the whole contract.
#
# MAINTENANCE: this file is dot-sourced by agentq.ps1's `recipe` arm, so Write-Journal / Now / Iso / P /
# $Root / $Session / the perf hooks are already in scope. It redefines none of them. It is deliberately
# dependency-light (a recipe runner that itself needs a workspace would be a worse tool).
#
# TOKENS (substituted before a step runs):
#   {agentq}  pwsh -NoProfile -File "<the agentq.ps1 beside this file>"   (there is no `agentq` shim on PATH)
#   {ps}      the ps/ directory of this checkout (parent of bin/)
#   {bin}     this directory (where agentq.ps1 and the helper scripts live)
#   {cwd}     the git top level of the caller's directory, or the caller's directory when not in a repo
#   {<param>} a -Param value (or the recipe's declared default)
#
# RECIPE FILE SHAPE (recipes/<name>.json):
#   {
#     "name": "gate-local",
#     "description": "one line an agent reads in `agentq recipe list`",
#     "params": { "Since": { "default": "24h", "description": "..." }, "Req": { "required": true } },
#     "steps": [
#       { "name": "gate", "run": "pwsh -NoProfile -File {ps}/devcloud/gate.ps1 -LocalOnly" },
#       { "name": "opt", "run": "...", "continueOnError": true, "cwd": "{cwd}" }
#     ]
#   }
# A step has: name (optional), run (REQUIRED), cwd (optional), continueOnError (optional bool).
# Parameters are validated BEFORE any step runs: an unknown -Param, or a missing required one, refuses
# the whole run with the declared list. That is what makes a recipe safe to put on a schedule.

$script:RecipeExit = 0

# --- registry ------------------------------------------------------------------------------------

function Get-RecipesDir {
  if ($env:AGENTQ_RECIPES_DIR) { return $env:AGENTQ_RECIPES_DIR }
  # beside bin/: ps/recipes in a checkout, <install root>/recipes once installed.
  Join-Path (Split-Path -Parent $PSScriptRoot) 'recipes'
}
function Get-RecipeFile([string]$name) { Join-Path (Get-RecipesDir) "$name.json" }

# Every recipe file, parsed, sorted by name. An unreadable file is reported as an error row rather than
# aborting `list` (one bad recipe must never hide the others - the same rule the tracker/registry tools use).
function Get-RecipeRegistry {
  $dir = Get-RecipesDir
  if (-not (Test-Path -LiteralPath $dir)) { return @() }
  $rows = @()
  foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
    try {
      $r = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
      $name = if ($r.PSObject.Properties['name'] -and "$($r.name)") { "$($r.name)" } else { $f.BaseName }
      $rows += [pscustomobject]@{ name = $name; description = "$(if ($r.PSObject.Properties['description']) { $r.description } else { '' })"; steps = @($r.steps).Count; file = $f.FullName; error = $null }
    } catch {
      $rows += [pscustomobject]@{ name = $f.BaseName; description = ''; steps = 0; file = $f.FullName; error = "$($_.Exception.Message)" }
    }
  }
  @($rows)
}

function Read-Recipe([string]$name) {
  if (-not $name) { throw 'recipe: a name is required (agentq recipe list)' }
  $f = Get-RecipeFile $name
  if (-not (Test-Path -LiteralPath $f)) { throw "recipe '$name': not found ($f). Run: agentq recipe list" }
  try { $r = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch { throw "recipe '$name': invalid JSON in $f - $($_.Exception.Message)" }
  if (-not $r.PSObject.Properties['steps'] -or @($r.steps).Count -eq 0) { throw "recipe '$name': no steps in $f" }
  $r
}

# --- parameters ----------------------------------------------------------------------------------

# Validate the given -Param map against the recipe's declaration and return the resolved values
# (given > default > ''), or throw naming exactly what is wrong. Runs BEFORE the first step.
function Resolve-RecipeParams($recipe, $name, [hashtable]$given) {
  $decl = @{}
  if ($recipe.PSObject.Properties['params'] -and $recipe.params) {
    foreach ($p in $recipe.params.PSObject.Properties) { $decl[$p.Name] = $p.Value }
  }
  foreach ($k in $given.Keys) {
    if (-not $decl.ContainsKey($k)) {
      $known = if ($decl.Count) { ($decl.Keys | Sort-Object) -join ', ' } else { '(none)' }
      throw "recipe '$name': unknown parameter -Param $k (declared: $known)"
    }
  }
  $vals = @{}
  foreach ($k in $decl.Keys) {
    $spec = $decl[$k]
    if ($given.ContainsKey($k)) { $vals[$k] = "$($given[$k])"; continue }
    if ($spec -and $spec.PSObject.Properties['default'] -and $null -ne $spec.default) { $vals[$k] = "$($spec.default)"; continue }
    if ($spec -and $spec.PSObject.Properties['required'] -and [bool]$spec.required) { throw "recipe '$name': missing required -Param $k" }
    $vals[$k] = ''
  }
  $vals
}

# Literal substitution: String.Replace replaces every occurrence and never treats a `$` in the value as a
# backreference (which `-replace` would). A value is data, not a pattern.
function Expand-RecipeText([string]$s, [hashtable]$vals, [hashtable]$builtins) {
  if ([string]::IsNullOrEmpty($s)) { return $s }
  $out = $s
  foreach ($k in $builtins.Keys) { $out = $out.Replace("{$k}", "$($builtins[$k])") }
  foreach ($k in $vals.Keys) { $out = $out.Replace("{$k}", "$($vals[$k])") }
  $out
}

# The token values a step may use. {agentq} carries its own `pwsh -NoProfile -File`, because there is no
# `agentq` executable on PATH (only agentq.ps1).
function Get-RecipeBuiltins {
  $agentq = Join-Path $PSScriptRoot 'agentq.ps1'
  $bin = $PSScriptRoot
  $ps = Split-Path -Parent $PSScriptRoot
  $cwd = (Get-Location).Path
  try {
    $top = "$(& git -C $cwd rev-parse --show-toplevel 2>$null)".Trim()
    if ($LASTEXITCODE -eq 0 -and $top) { $cwd = ($top -replace '/', '\') }
  } catch {}
  @{
    agentq = "pwsh -NoProfile -File `"$agentq`""
    ps     = $ps
    bin    = $bin
    cwd    = $cwd
  }
}

# --- step execution ------------------------------------------------------------------------------

# One perf record per step, in the SAME store `agentq perf` reads (resource `recipe:<name>`, lane
# `recipe`), so recipe wall times show up beside the lane timings with no new report and no new file
# format. Wrapped: a perf failure must never fail a recipe (agentq-perf.ps1's own rule).
function Write-RecipePerf([string]$recipeName, [string]$step, [double]$durSec, [int]$exit, [bool]$ok) {
  if (-not (Get-Command Add-PerfLine -ErrorAction SilentlyContinue)) { return }
  try {
    $row = [ordered]@{
      ts = [long]([DateTimeOffset](Now)).ToUnixTimeSeconds()
      w = 0.0; h = $durSec; d = $durSec; x = $exit
      rc = "recipe:$recipeName"; rp = 'recipes'; ln = 'recipe'; kd = 'recipe'
      ok = $ok; oc = $(if ($ok) { 'ok' } else { 'fail' })
      ss = "$Session"; hs = [Environment]::MachineName; us = [Environment]::UserName
      st = (Iso (Now)); aq = ''; rs = ''; ps = $step; cm = ''
    }
    Add-PerfLine (Get-PerfFile 'recipes') (ConvertTo-PerfLine $row)
  } catch {}
}

# Run ONE step. Returns a hashtable { ok; exit; durSec; name }, never throws for a non-zero exit (the
# caller decides whether that is fatal). It DOES throw for a malformed step (no `run`).
function Invoke-RecipeStep($step, [int]$idx, [int]$total, [hashtable]$vals, [hashtable]$builtins, [string]$repoRoot, [string]$recipeName) {
  $name = if ($step.PSObject.Properties['name'] -and "$($step.name)") { "$($step.name)" } else { "step-$idx" }
  if (-not $step.PSObject.Properties['run'] -or -not "$($step.run)") { throw "recipe '$recipeName' step '$name': a 'run' command is required" }
  $run = Expand-RecipeText "$($step.run)" $vals $builtins
  $cwd = $repoRoot
  if ($step.PSObject.Properties['cwd'] -and "$($step.cwd)") { $cwd = Expand-RecipeText "$($step.cwd)" $vals $builtins }
  $cont = [bool]($step.PSObject.Properties['continueOnError'] -and $step.continueOnError)
  $t0 = Now
  $out = @()
  Push-Location -LiteralPath $cwd
  try { $out = @(& pwsh -NoProfile -Command $run 2>&1) ; $code = $LASTEXITCODE } finally { Pop-Location }
  $dur = [math]::Round(((Now) - $t0).TotalSeconds, 3)
  $ok = ($code -eq 0)
  Write-Journal @{ event = 'recipe-step'; resource = "recipe:$recipeName"; recipe = $recipeName; step = $name; index = $idx; exit = $code; durMs = [int]($dur * 1000); ok = $ok; cont = $cont; cwd = $cwd; cmd = $run }
  Write-RecipePerf $recipeName $name $dur ([int]$code) $ok
  [pscustomobject]@{ name = $name; ok = $ok; exit = [int]$code; durSec = $dur; continueOnError = $cont; output = $out }
}

# --- run -----------------------------------------------------------------------------------------

function Get-RecipeRunRepoRoot {
  $cwd = (Get-Location).Path
  try { $top = "$(& git -C $cwd rev-parse --show-toplevel 2>$null)".Trim(); if ($LASTEXITCODE -eq 0 -and $top) { return ($top -replace '/', '\') } } catch {}
  $cwd
}

function Invoke-RecipeRun {
  param([string[]]$Rest)
  $name = $null; $given = @{}; $detach = $false; $json = $false
  $i = 0
  while ($i -lt $Rest.Count) {
    $a = "$($Rest[$i])"
    if ($a -in '--detach', '-detach') { $detach = $true; $i++; continue }
    if ($a -in '--json', '-json') { $json = $true; $i++; continue }
    if ($a -match '^-param$' -or $a -match '^-Param$') {
      if ($i + 1 -ge $Rest.Count) { [Console]::Error.WriteLine('recipe run: -Param needs k=v'); $script:RecipeExit = 2; return }
      $kv = "$($Rest[$i + 1])"
      $eq = $kv.IndexOf('=')
      if ($eq -lt 1) { [Console]::Error.WriteLine("recipe run: -Param wants k=v (got '$kv')"); $script:RecipeExit = 2; return }
      $given[$kv.Substring(0, $eq)] = $kv.Substring($eq + 1)
      $i += 2; continue
    }
    if ($a -like '-*') { [Console]::Error.WriteLine("recipe run: unknown flag '$a' (usage: agentq recipe run <name> [-Param k=v ...] [--detach])"); $script:RecipeExit = 2; return }
    if (-not $name) { $name = $a; $i++; continue }
    [Console]::Error.WriteLine("recipe run: unexpected argument '$a'"); $script:RecipeExit = 2; return
  }
  if (-not $name) {
    [Console]::Error.WriteLine('recipe run: a recipe name is required (agentq recipe list)')
    $script:RecipeExit = 2; return
  }
  # Validate BEFORE doing anything: a bad param must not fire a step, and must not be launched detached.
  $recipe = $null
  try { $recipe = Read-Recipe $name } catch { [Console]::Error.WriteLine("agentq: $($_.Exception.Message)"); $script:RecipeExit = 2; return }
  $vals = $null
  try { $vals = Resolve-RecipeParams $recipe $name $given } catch { [Console]::Error.WriteLine("agentq: $($_.Exception.Message)"); $script:RecipeExit = 2; return }

  if ($detach) { Invoke-RecipeDetached $name $given; return }

  $repoRoot = Get-RecipeRunRepoRoot
  $builtins = Get-RecipeBuiltins
  $steps = @($recipe.steps)
  $total = $steps.Count
  Write-Journal @{ event = 'recipe-run'; resource = "recipe:$name"; recipe = $name; steps = $total; params = @($vals.Keys); cwd = $repoRoot }
  Write-Output "recipe $name - $total step(s) in $repoRoot"
  $t0 = Now
  $done = 0; $failed = $null
  for ($n = 0; $n -lt $total; $n++) {
    $res = $null
    try { $res = Invoke-RecipeStep $steps[$n] ($n + 1) $total $vals $builtins $repoRoot $name }
    catch { [Console]::Error.WriteLine("agentq: $($_.Exception.Message)"); $script:RecipeExit = 1; return }
    $done++
    $mark = if ($res.ok) { 'OK  ' } else { 'FAIL' }
    Write-Output ("  [{0}/{1}] {2,-24} {3} {4,8:N2}s  exit {5}" -f ($n + 1), $total, $res.name, $mark, $res.durSec, $res.exit)
    if (-not $res.ok) {
      if ($res.continueOnError) { Write-Output "        (continueOnError: carrying on)"; continue }
      $failed = $res
      if ($res.output.Count) { Write-Output '        --- output ---'; $res.output | Select-Object -Last 20 | ForEach-Object { Write-Output "        $_" } }
      break
    }
  }
  $dur = [math]::Round(((Now) - $t0).TotalSeconds, 3)
  if ($failed) {
    Write-Journal @{ event = 'recipe-fail'; resource = "recipe:$name"; recipe = $name; step = $failed.name; exit = $failed.exit; done = $done; steps = $total; durSec = $dur }
    if ($json) { [pscustomobject]@{ recipe = $name; ok = $false; step = $failed.name; exit = $failed.exit; done = $done; steps = $total; durSec = $dur } | ConvertTo-Json -Compress }
    else { Write-Output ("recipe {0}  FAIL at step {1}/{2} '{3}' (exit {4}) after {5}s" -f $name, $done, $total, $failed.name, $failed.exit, $dur) }
    $script:RecipeExit = 1; return
  }
  Write-Journal @{ event = 'recipe-done'; resource = "recipe:$name"; recipe = $name; done = $done; steps = $total; durSec = $dur }
  if ($json) { [pscustomobject]@{ recipe = $name; ok = $true; done = $done; steps = $total; durSec = $dur } | ConvertTo-Json -Compress }
  else { Write-Output ("recipe {0}  OK  {1}/{2} steps  {3}s" -f $name, $done, $total, $dur) }
  $script:RecipeExit = 0
}

# "Fire and forget": launch the SAME run as a registered background job (bin/job-start.ps1, the existing
# plumbing) and return at once with the job id and its log path. The job re-enters `recipe run` without
# --detach, so the detached half never recurses.
function Invoke-RecipeDetached([string]$name, [hashtable]$given) {
  $js = Join-Path $PSScriptRoot 'job-start.ps1'
  $agentq = Join-Path $PSScriptRoot 'agentq.ps1'
  $params = @()
  foreach ($k in $given.Keys) { $params += @('-Param', "$k=$($given[$k])") }
  $inner = (@('recipe', 'run', $name) + $params) -join ' '
  if (-not (Test-Path -LiteralPath $js)) {
    [Console]::Error.WriteLine("agentq: recipe run --detach needs $js (background job plumbing); not found")
    $script:RecipeExit = 2; return
  }
  $jobArgs = @('-NoProfile', '-File', $js, '-Label', "recipe:$name", '-Command', "pwsh -NoProfile -File `"$agentq`" $inner", '-ExpectedMin', '10')
  $out = @(& pwsh @jobArgs 2>&1)
  $code = $LASTEXITCODE
  # job-start prints "job <id>", "log <path>", "wait ...". Re-print them and take the id for -Json.
  Write-Journal @{ event = 'recipe-detach'; resource = "recipe:$name"; recipe = $name; ok = ($code -eq 0) }
  if ($out.Count) { $out | ForEach-Object { Write-Output "$_" } }
  if ($code -ne 0) { [Console]::Error.WriteLine("recipe run --detach: job-start exited $code"); $script:RecipeExit = $code; return }
  $script:RecipeExit = 0
}

# --- schedule (Windows Task Scheduler - the existing recurring-work plumbing) ---------------------

# Parse `15m` / `2h` / `90s` into minutes. Task Scheduler's finest granularity is 1 minute.
function ConvertTo-RecipeMinutes([string]$every) {
  if (-not $every) { throw 'recipe schedule: -Every is required (e.g. -Every 15m)' }
  $m = [regex]::Match($every.Trim(), '^(?<n>\d+)\s*(?<u>s|m|h)?$')
  if (-not $m.Success) { throw "recipe schedule: -Every wants e.g. 30s|15m|2h (got '$every')" }
  $n = [int]$m.Groups['n'].Value
  switch -Regex ($m.Groups['u'].Value) {
    '^h$' { $n * 60 }
    '^s$' { [math]::Max(1, [int][math]::Ceiling($n / 60.0)) }
    default { $n }
  }
}

function Get-RecipeTaskName([string]$name) { "agentq-recipe-$name" }

# The hidden launcher, EXACTLY like the other registrars (install-tracker-scan-task.ps1): a bare console
# host as a task action flashes a window on every tick under an Interactive logon, so the action is
# `wscript.exe hidden-run.vbs --wait <pwsh> ...`. The `--wait` makes LastTaskResult the runner's exit code.
function Get-RecipeHiddenRunVbs {
  if ($env:AGENTQ_HIDDEN_RUN_VBS -and (Test-Path -LiteralPath $env:AGENTQ_HIDDEN_RUN_VBS)) { return $env:AGENTQ_HIDDEN_RUN_VBS }
  foreach ($p in @((Join-Path $PSScriptRoot 'hidden-run.vbs'), 'E:\gh\vmui\scripts\hidden-run.vbs')) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  $null
}

function Invoke-RecipeSchedule {
  param([string[]]$Rest)
  $name = $null; $every = $null; $whatIf = $false
  $i = 0
  while ($i -lt $Rest.Count) {
    $a = "$($Rest[$i])"
    if ($a -match '^-every$') { if ($i + 1 -ge $Rest.Count) { [Console]::Error.WriteLine('recipe schedule: -Every needs a value'); $script:RecipeExit = 2; return }; $every = "$($Rest[$i + 1])"; $i += 2; continue }
    if ($a -in '--whatif', '-whatif', '--dry-run', '-dryrun') { $whatIf = $true; $i++; continue }
    if ($a -like '-*') { [Console]::Error.WriteLine("recipe schedule: unknown flag '$a'"); $script:RecipeExit = 2; return }
    if (-not $name) { $name = $a; $i++; continue }
    [Console]::Error.WriteLine("recipe schedule: unexpected argument '$a'"); $script:RecipeExit = 2; return
  }
  if (-not $name) { [Console]::Error.WriteLine('recipe schedule: a recipe name is required'); $script:RecipeExit = 2; return }
  $minutes = $null
  try { $minutes = ConvertTo-RecipeMinutes $every } catch { [Console]::Error.WriteLine("agentq: $($_.Exception.Message)"); $script:RecipeExit = 2; return }
  # The recipe must exist and be VALID (params with defaults/optional only - a schedule cannot prompt).
  $recipe = $null
  try { $recipe = Read-Recipe $name } catch { [Console]::Error.WriteLine("agentq: $($_.Exception.Message)"); $script:RecipeExit = 2; return }
  try {
    $req = @()
    if ($recipe.PSObject.Properties['params'] -and $recipe.params) {
      foreach ($p in $recipe.params.PSObject.Properties) {
        $spec = $p.Value
        $hasDefault = $spec -and $spec.PSObject.Properties['default'] -and $null -ne $spec.default
        $isReq = $spec -and $spec.PSObject.Properties['required'] -and [bool]$spec.required
        if ($isReq -and -not $hasDefault) { $req += $p.Name }
      }
    }
    if ($req.Count) { throw "recipe '$name' needs required -Param $($req -join ', ') with no default: a schedule cannot prompt, so give it a default or run it by hand" }
  } catch { [Console]::Error.WriteLine("agentq: $($_.Exception.Message)"); $script:RecipeExit = 2; return }

  $agentq = Join-Path $PSScriptRoot 'agentq.ps1'
  $pwshExe = (Get-Command pwsh).Source
  $vbs = Get-RecipeHiddenRunVbs
  if ($vbs) { $action = 'wscript.exe "{0}" --wait "{1}" -NoProfile -ExecutionPolicy Bypass -File "{2}" recipe run {3}' -f $vbs, $pwshExe, $agentq, $name }
  else { $action = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" recipe run {2}' -f $pwshExe, $agentq, $name }
  $taskName = Get-RecipeTaskName $name
  $sc = 'MINUTE'; $mo = "$minutes"

  $recDir = Join-Path $Root 'recipes\schedules'
  if ($whatIf) {
    Write-Output "schtasks /Create /TN $taskName /SC $sc /MO $mo /RU $env:USERNAME /F /TR `"$action`""
    Write-Output "(WhatIf: not registering; record would be $recDir\$name.json)"
    $script:RecipeExit = 0; return
  }
  $tr = & schtasks.exe /Create /TN $taskName /SC $sc /MO $mo /RU $env:USERNAME /F /TR $action 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { [Console]::Error.WriteLine("recipe schedule: schtasks failed (exit $LASTEXITCODE): $($tr.Trim())"); $script:RecipeExit = 1; return }
  # A console host as a task action is what flashes the window; if we had to fall back, say so loudly.
  if (-not $vbs) { Write-Output "note: hidden-run.vbs was not found (set AGENTQ_HIDDEN_RUN_VBS); the task launches pwsh directly and may flash a window on each tick" }
  New-Item -ItemType Directory -Force -Path $recDir | Out-Null
  [IO.File]::WriteAllText((Join-Path $recDir "$name.json"), ([ordered]@{ name = $name; everyMin = $minutes; taskName = $taskName; action = $action; at = (Iso (Now)) } | ConvertTo-Json -Compress) + "`n", [Text.UTF8Encoding]::new($false))
  Write-Journal @{ event = 'recipe-schedule'; resource = "recipe:$name"; recipe = $name; taskName = $taskName; everyMin = $minutes; hidden = [bool]$vbs }
  # Read back the definition: /Create reporting SUCCESS says nothing about what was stored.
  $back = (& schtasks.exe /query /tn $taskName /v /fo list 2>&1) -join "`n"
  if ($back -notmatch [regex]::Escape("recipe run $name")) { [Console]::Error.WriteLine('recipe schedule: read-back does not name the recipe command - registration did not land'); $script:RecipeExit = 1; return }
  Write-Output "scheduled '$name' every $minutes min as task '$taskName' (LastTaskResult carries the runner's exit). Stop it: agentq recipe unschedule $name"
  $script:RecipeExit = 0
}

function Invoke-RecipeUnschedule {
  param([string[]]$Rest)
  $name = "$($Rest | Select-Object -First 1)"
  if (-not $name -or $name -like '-*') { [Console]::Error.WriteLine('recipe unschedule: a recipe name is required'); $script:RecipeExit = 2; return }
  $taskName = Get-RecipeTaskName $name
  $out = & schtasks.exe /Delete /TN $taskName /F 2>&1 | Out-String
  $code = $LASTEXITCODE
  $rec = Join-Path $Root "recipes\schedules\$name.json"
  if (Test-Path -LiteralPath $rec) { Remove-Item -LiteralPath $rec -Force -ErrorAction SilentlyContinue }
  Write-Journal @{ event = 'recipe-unschedule'; resource = "recipe:$name"; recipe = $name; taskName = $taskName; exit = $code }
  if ($code -ne 0 -and $out -notmatch 'cannot find|does not exist|ERROR: The system cannot find') {
    [Console]::Error.WriteLine("recipe unschedule: schtasks failed (exit $code): $($out.Trim())"); $script:RecipeExit = 1; return
  }
  Write-Output "unscheduled '$name' (task '$taskName')"
  $script:RecipeExit = 0
}

# --- list ----------------------------------------------------------------------------------------

function Show-RecipeList {
  param([switch]$Json)
  $rows = @(Get-RecipeRegistry)
  if ($Json) { @{ recipes = $rows } | ConvertTo-Json -Depth 5; return }
  if (-not $rows.Count) { Write-Output "no recipes in $(Get-RecipesDir)"; return }
  Write-Output "recipes ($(Get-RecipesDir)):"
  foreach ($r in $rows) {
    if ($r.error) { Write-Output ("  {0,-16} ERROR {1}" -f $r.name, $r.error); continue }
    Write-Output ("  {0,-16} {1,2} step(s)  {2}" -f $r.name, $r.steps, $r.description)
  }
  Write-Output ''
  Write-Output 'run:  agentq recipe run <name> [-Param k=v ...] [--detach]'
  Write-Output 'cron: agentq recipe schedule <name> -Every 15m   |   agentq recipe unschedule <name>'
}

# --- entry point (called from agentq.ps1's `recipe` arm) ------------------------------------------

# NOTE: the parameter must NOT be named `-Args`/`$args` - that name is PowerShell's automatic variable and
# a parameter that claims it silently binds NOTHING (measured: `TestP -Args @('run','ok')` printed
# count=0), so every `recipe run <name>` fell through to the empty-subcommand LIST.
function Invoke-Recipe {
  param([string[]]$ArgList)
  $script:RecipeExit = 0
  $list = @($ArgList)
  $sub = if ($list.Count) { "$($list[0])".ToLowerInvariant() } else { '' }
  switch ($sub) {
    '' { Show-RecipeList; $script:RecipeExit = 0 }
    'list' { Show-RecipeList -Json:($list -contains '--json' -or $list -contains '-json') }
    'run' { Invoke-RecipeRun ($list | Select-Object -Skip 1) }
    'schedule' { Invoke-RecipeSchedule ($list | Select-Object -Skip 1) }
    'unschedule' { Invoke-RecipeUnschedule ($list | Select-Object -Skip 1) }
    default {
      [Console]::Error.WriteLine("agentq: unknown recipe subcommand '$sub'")
      [Console]::Error.WriteLine('  usage: agentq recipe list | run <name> [-Param k=v ...] [--detach] | schedule <name> -Every 15m | unschedule <name>')
      $script:RecipeExit = 2
    }
  }
}
