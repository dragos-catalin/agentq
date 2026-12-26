# agentq load probe (ADR 0009 stage 0, OQ-004). Dot-sourced by agentq.ps1 and by the agentq-sync loop
# (PowerShell 7); depends on neither.
#
# The probe is the start latency of a trivial process (`cmd /d /c exit`, `/bin/sh -c "exit 0"` elsewhere).
# CPU percent says little on a machine that is busy all day: at 100 % CPU a trivial process still started
# in about 100 ms (measured 2026-11-11), while the days when terminals needed 5 to 60 s to open are exactly
# the days this number climbs. One sample costs one process start.
#
#   <root>/load/probe.json             last sample + the last `keep` samples (shared by every caller)
#   <root>/load/probe-yyyyMMdd.jsonl   one line per sample, read by `agentq slo` (5-minute buckets)
#
# Callers: `agentq run` and `agentq lease` while they decide admission, and the agentq-sync loop once a
# minute so the number is fresh even when nothing queues. `agentq status` only READS the file.
# Test seam: AGENTQ_PROBE_FAKE = a file holding the number of milliseconds to report (no process starts).
#
# Owner presence (OQ-005): every sample also records `idleSec`, the seconds since the last keyboard or mouse
# input in this logon session (GetLastInputInfo). $null when it cannot be read (no interactive session, not
# Windows). The agent limit reads it from the shared record. Test seam: AGENTQ_IDLE_FAKE = a file holding seconds.

function Get-ProbeFile([string]$root) { Join-Path (Join-Path $root 'load') 'probe.json' }
function ConvertTo-ProbeUtc($v) {
  if ($null -eq $v -or "$v" -eq '') { return $null }
  if ($v -is [datetime]) { return $v.ToUniversalTime() }
  try { [DateTimeOffset]::Parse("$v", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } catch { $null }
}
$script:AqIdleNative = $null
function Measure-InputIdleSec {
  if ($env:AGENTQ_IDLE_FAKE) {
    try { return [double]::Parse("$([IO.File]::ReadAllText($env:AGENTQ_IDLE_FAKE))".Trim(), [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
  }
  if (-not $IsWindows) { return $null }
  try {
    if (-not $script:AqIdleNative) {
      # A P/Invoke stub built with Reflection.Emit: no C# compile (Add-Type costs 0.3 to 1 s per process).
      $ab = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly([Reflection.AssemblyName]::new('AgentqIdle'), [Reflection.Emit.AssemblyBuilderAccess]::Run)
      $tb = $ab.DefineDynamicModule('AgentqIdle').DefineType('AgentqIdle.Native', [Reflection.TypeAttributes]'Public, Class')
      $mb = $tb.DefinePInvokeMethod('GetLastInputInfo', 'user32.dll', [Reflection.MethodAttributes]'Public, Static, PinvokeImpl', [Reflection.CallingConventions]::Standard, [bool], [Type[]]@([byte[]]), [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Auto)
      $mb.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
      $script:AqIdleNative = $tb.CreateType()
    }
    # LASTINPUTINFO { UINT cbSize = 8; DWORD dwTime } as 8 bytes; dwTime is a 32-bit tick count that wraps.
    $buf = [byte[]]::new(8); $buf[0] = 8
    $native = $script:AqIdleNative
    if (-not $native::GetLastInputInfo($buf)) { return $null }
    $last = [long][BitConverter]::ToUInt32($buf, 4)
    $now = [long]([Environment]::TickCount64 -band 0xFFFFFFFFL)
    [math]::Round((($now - $last + 4294967296L) % 4294967296L) / 1000, 1)
  } catch { $null }
}
# REAL PRESSURE (2026-12-25, coordinator ba444d3f). The start probe alone said SATURATED (median ~985 ms over a 400 ms
# limit) on a 32-core box whose busiest process used 3.9 % CPU with 96.6 of 191.8 GB RAM free: ~1,100 live processes
# make every process start slow without the machine being short of anything, and the hold then blocked slots and gates.
# Each sample also records what the machine is short of: CPU busy over the interval since the previous sample
# (GetSystemTimes deltas, so no extra wait), available RAM and available commit (GlobalMemoryStatusEx). Both P/Invoke
# stubs are built with Reflection.Emit (no compiler at agentq start). $null when unreadable or not Windows.
# Test seam: AGENTQ_PRESSURE_FAKE = a file holding JSON { cpuBusyPct, availPhysGB, availCommitGB }.
$script:AqSysNative = $null
function Get-AqSysNative {
  if ($script:AqSysNative) { return $script:AqSysNative }
  $ab = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly([Reflection.AssemblyName]::new('AgentqSys'), [Reflection.Emit.AssemblyBuilderAccess]::Run)
  $tb = $ab.DefineDynamicModule('AgentqSys').DefineType('AgentqSys.Native', [Reflection.TypeAttributes]'Public, Class')
  $st = [Reflection.MethodAttributes]'Public, Static, PinvokeImpl'
  $m1 = $tb.DefinePInvokeMethod('GetSystemTimes', 'kernel32.dll', $st, [Reflection.CallingConventions]::Standard, [bool], [Type[]]@([byte[]], [byte[]], [byte[]]), [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Auto)
  $m1.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
  $m2 = $tb.DefinePInvokeMethod('GlobalMemoryStatusEx', 'kernel32.dll', $st, [Reflection.CallingConventions]::Standard, [bool], [Type[]]@([byte[]]), [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Auto)
  $m2.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
  $script:AqSysNative = $tb.CreateType()
  $script:AqSysNative
}
function Measure-SystemPressure {
  if ($env:AGENTQ_PRESSURE_FAKE) {
    try { return ([IO.File]::ReadAllText($env:AGENTQ_PRESSURE_FAKE) | ConvertFrom-Json -AsHashtable) } catch { return $null }
  }
  # A test that fakes the LATENCY and says nothing about pressure must not read this machine's real CPU and memory:
  # its verdict would follow the box. Unknown pressure = the latency-only verdict (Get-LoadVerdict, fail closed).
  if ($env:AGENTQ_PROBE_FAKE) { return $null }
  if (-not $IsWindows) { return $null }
  try {
    $n = Get-AqSysNative
    $i = [byte[]]::new(8); $k = [byte[]]::new(8); $u = [byte[]]::new(8)
    if (-not $n::GetSystemTimes($i, $k, $u)) { return $null }
    # MEMORYSTATUSEX: dwLength(0) dwMemoryLoad(4) ullTotalPhys(8) ullAvailPhys(16) ullTotalPageFile(24) ullAvailPageFile(32) ...
    $m = [byte[]]::new(64); [BitConverter]::GetBytes([uint32]64).CopyTo($m, 0)
    if (-not $n::GlobalMemoryStatusEx($m)) { return $null }
    [ordered]@{
      idle = [BitConverter]::ToInt64($i, 0); kernel = [BitConverter]::ToInt64($k, 0); user = [BitConverter]::ToInt64($u, 0)
      availPhysGB = [math]::Round([BitConverter]::ToUInt64($m, 16) / 1GB, 2)
      availCommitGB = [math]::Round([BitConverter]::ToUInt64($m, 32) / 1GB, 2)
    }
  } catch { $null }
}
# CPU busy percent between two GetSystemTimes readings (kernel time includes idle time). $null when not computable.
function Get-CpuBusyPct($prev, $cur) {
  if (-not $prev -or -not $cur -or $null -eq $prev['idle'] -or $null -eq $cur['idle']) { return $null }
  $di = [double]$cur['idle'] - [double]$prev['idle']
  $dt = ([double]$cur['kernel'] - [double]$prev['kernel']) + ([double]$cur['user'] - [double]$prev['user'])
  if ($dt -le 0 -or $di -lt 0) { return $null }
  [math]::Round([math]::Max(0, [math]::Min(100, 100 * (1 - $di / $dt))), 1)
}
function Measure-ProcessStart {
  if ($env:AGENTQ_PROBE_FAKE) {
    try { return [double]::Parse("$([IO.File]::ReadAllText($env:AGENTQ_PROBE_FAKE))".Trim(), [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
  }
  try {
    $psi = if ($IsWindows) { [Diagnostics.ProcessStartInfo]::new('cmd.exe', '/d /c exit') } else { [Diagnostics.ProcessStartInfo]::new('/bin/sh', '-c "exit 0"') }
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = [Diagnostics.Process]::Start($psi)
    # A machine where this takes 15 s is saturated beyond doubt: report the cap instead of waiting longer.
    if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch {}; $p.Dispose(); return 15000.0 }
    $sw.Stop(); $p.Dispose()
    [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
  } catch { $null }
}
# Read-only. $null when there is no sample yet or the file cannot be read.
function Read-LoadProbe([string]$root) {
  $f = Get-ProbeFile $root
  if (-not [IO.File]::Exists($f)) { return $null }
  for ($i = 0; $i -lt 3; $i++) {
    try { return ([IO.File]::ReadAllText($f) | ConvertFrom-Json -AsHashtable -DateKind String) } catch { Start-Sleep -Milliseconds 30 }
  }
  $null
}
# Takes a new sample when the shared one is older than $everySec, else returns the shared one. Never
# throws and never blocks on another caller: if someone else is sampling, the previous record comes back.
function Invoke-LoadProbe([string]$root, [double]$everySec = 20, [int]$keep = 12, [string]$src = 'agentq', $cpu = $null) {
  $prev = Read-LoadProbe $root
  if ($prev -and $prev['at']) {
    $at = ConvertTo-ProbeUtc $prev['at']
    if ($at -and ([DateTime]::UtcNow - $at).TotalSeconds -lt $everySec) { return $prev }
  }
  $m = [Threading.Mutex]::new($false, 'Global\agentq-probe-' + ($root.ToLowerInvariant() -replace '[^a-z0-9]', '_'))
  $got = $false
  try {
    try { $got = $m.WaitOne(0) } catch [Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { return $prev }
    $ms = Measure-ProcessStart
    if ($null -eq $ms) { return $prev }
    $idle = Measure-InputIdleSec
    $sys = Measure-SystemPressure
    $now = [DateTime]::UtcNow
    $busy = $null; $phys = $null; $commit = $null
    if ($sys) {
      $busy = if ($sys.Contains('cpuBusyPct')) { $sys['cpuBusyPct'] } else { Get-CpuBusyPct $(if ($prev) { $prev['sys'] } else { $null }) $sys }
      if ($sys.Contains('availPhysGB')) { $phys = $sys['availPhysGB'] }
      if ($sys.Contains('availCommitGB')) { $commit = $sys['availCommitGB'] }
    }
    $samples = [Collections.Generic.List[object]]::new()
    if ($prev -and $prev['samples']) {
      foreach ($s in @($prev['samples'])) {
        if (-not $s -or $null -eq $s['ms']) { continue }
        $e = [ordered]@{ t = "$($s['t'])"; ms = [double]$s['ms'] }
        foreach ($pk in 'cpuBusyPct', 'availPhysGB', 'availCommitGB') { if ($s.Contains($pk) -and $null -ne $s[$pk]) { $e[$pk] = [double]$s[$pk] } }
        $samples.Add($e)
      }
    }
    $cur = [ordered]@{ t = $now.ToString('o'); ms = [double]$ms }
    if ($null -ne $busy) { $cur.cpuBusyPct = [double]$busy }
    if ($null -ne $phys) { $cur.availPhysGB = [double]$phys }
    if ($null -ne $commit) { $cur.availCommitGB = [double]$commit }
    $samples.Add($cur)
    while ($samples.Count -gt $keep) { $samples.RemoveAt(0) }
    $rec = [ordered]@{ v = 1; at = $now.ToString('o'); ms = [double]$ms; src = $src; cpu = $cpu; idleSec = $idle; samples = @($samples) }
    # the raw GetSystemTimes reading, for the next sample's CPU delta
    if ($sys -and $sys.Contains('idle')) { $rec.sys = [ordered]@{ idle = $sys['idle']; kernel = $sys['kernel']; user = $sys['user'] } }
    $dir = Join-Path $root 'load'
    [void][IO.Directory]::CreateDirectory($dir)
    $f = Get-ProbeFile $root
    $utf8 = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllText("$f.$PID.tmp", ($rec | ConvertTo-Json -Compress -Depth 4), $utf8)
    [IO.File]::Move("$f.$PID.tmp", $f, $true)
    $line = ([ordered]@{ ts = $now.ToString('o'); ms = [double]$ms; cpu = $cpu; src = $src; idleSec = $idle; cpuBusyPct = $busy; availPhysGB = $phys; availCommitGB = $commit } | ConvertTo-Json -Compress) + "`n"
    [IO.File]::AppendAllText((Join-Path $dir ("probe-{0}.jsonl" -f $now.ToString('yyyyMMdd'))), $line, $utf8)
    return (Read-LoadProbe $root)
  } catch { return $prev }
  finally { if ($got) { try { $m.ReleaseMutex() } catch {} }; $m.Dispose() }
}
# Saturated = the median of the last $window samples taken within $staleSec is above $probeMs, with at
# least 3 such samples. Fewer samples = unknown = not saturated (admission stays open).
# With $pressure (2026-12-25, coordinator ba444d3f: "make admission saturation require real pressure"), a slow start
# is only half of it: the machine must ALSO be short of something in the same fresh window - CPU busy at or over
# cpuBusyPct (median), or the lowest available RAM / commit under minFreeRamGB / minFreeCommitGB. FAIL CLOSED: a window
# whose samples carry no pressure fields (an older sampler wrote them) keeps the latency-only verdict. $pressure =
# @{ require; cpuBusyPct; minFreeRamGB; minFreeCommitGB }; require=$false is the latency-only rule of 2026-11-11.
function Get-LoadVerdict($probe, [double]$probeMs = 400, [int]$window = 5, [double]$staleSec = 300, $pressure = $null) {
  $r = @{ saturated = $false; median = $null; last = $null; ageSec = $null; n = 0; thresholdMs = $probeMs; src = ''; latencyHigh = $false; pressure = $null }
  if (-not $probe) { return $r }
  $now = [DateTime]::UtcNow
  $at = ConvertTo-ProbeUtc $probe['at']
  if ($at) { $r.ageSec = [math]::Round(($now - $at).TotalSeconds) }
  if ($null -ne $probe['ms']) { $r.last = [double]$probe['ms'] }
  $r.src = "$($probe['src'])"
  $freshS = @(foreach ($s in @($probe['samples'])) {
      if (-not $s) { continue }
      $t = ConvertTo-ProbeUtc $s['t']
      if ($t -and ($now - $t).TotalSeconds -le $staleSec -and $null -ne $s['ms']) { $s }
    })
  if ($freshS.Count -gt $window) { $freshS = @($freshS | Select-Object -Last $window) }
  $fresh = @($freshS | ForEach-Object { [double]$_['ms'] })
  $r.n = $fresh.Count
  if ($fresh.Count) {
    $sorted = @($fresh | Sort-Object)
    $mid = [int][math]::Floor($sorted.Count / 2)
    $r.median = if ($sorted.Count % 2) { $sorted[$mid] } else { [math]::Round(($sorted[$mid - 1] + $sorted[$mid]) / 2, 1) }
    $r.latencyHigh = ($fresh.Count -ge [math]::Min(3, $window)) -and ($r.median -gt $probeMs)
    $r.saturated = $r.latencyHigh
  }
  if ($pressure -and $pressure['require'] -and $freshS.Count) {
    $cpus = @($freshS | Where-Object { $_.Contains('cpuBusyPct') -and $null -ne $_['cpuBusyPct'] } | ForEach-Object { [double]$_['cpuBusyPct'] } | Sort-Object)
    $rams = @($freshS | Where-Object { $_.Contains('availPhysGB') -and $null -ne $_['availPhysGB'] } | ForEach-Object { [double]$_['availPhysGB'] })
    $cmts = @($freshS | Where-Object { $_.Contains('availCommitGB') -and $null -ne $_['availCommitGB'] } | ForEach-Object { [double]$_['availCommitGB'] })
    $p = [ordered]@{ known = ($cpus.Count + $rams.Count + $cmts.Count) -gt 0; cpuBusyPct = $null; availPhysGB = $null; availCommitGB = $null; reasons = @() }
    if ($cpus.Count) { $p.cpuBusyPct = $cpus[[int][math]::Floor($cpus.Count / 2)]; if ($p.cpuBusyPct -ge [double]$pressure['cpuBusyPct']) { $p.reasons += "CPU $($p.cpuBusyPct) % busy (>= $($pressure['cpuBusyPct']) %)" } }
    if ($rams.Count) { $p.availPhysGB = ($rams | Measure-Object -Minimum).Minimum; if ($p.availPhysGB -lt [double]$pressure['minFreeRamGB']) { $p.reasons += "RAM $($p.availPhysGB) GB free (< $($pressure['minFreeRamGB']) GB)" } }
    if ($cmts.Count) { $p.availCommitGB = ($cmts | Measure-Object -Minimum).Minimum; if ($p.availCommitGB -lt [double]$pressure['minFreeCommitGB']) { $p.reasons += "commit $($p.availCommitGB) GB free (< $($pressure['minFreeCommitGB']) GB)" } }
    $r.pressure = $p
    if ($p.known) { $r.saturated = $r.latencyHigh -and ($p.reasons.Count -gt 0) }
  }
  $r
}
