<#
.SYNOPSIS
  Physical signals for agent events: room bulbs, turzx desk screen, ESP32.

.DESCRIPTION
  Registered for preToolUse and Stop in codai-hooks.json. Never blocks
  (always exit 0) and never waits on the network for more than 1.5 s.

    preToolUse  askQuestions        -> POST event=ask   (aggressive pulse, holds)
    preToolUse  any other tool      -> DELETE           (cancel an active ask)
    preToolUse  blocked by guard    -> handled in guard-tooluse.ps1 (event=blocked)
    Stop                            -> POST event=done  (calm fade)

  Destination is vmui on this PC (http://127.0.0.1:3737/api/copilot/event),
  which fans out to Home Assistant scripts, the turzx overlay and the ESP32
  message. Token = ESP_DISPLAY_TOKEN from E:\gh\vmui\.private\credentials.env.

  Per-event on/off, colours, quiet hours and movie-mute live in vmui
  (/home -> Copilot signals), not here.
#>
$ErrorActionPreference = 'SilentlyContinue'
# 2026-12-01 (owner ticket 2026-12-01T00:47Z): when hook-stop.ps1 runs this hook IN-PROCESS,
# stdin is already consumed by the multiplexer, which passes the payload through CODAI_HOOK_PAYLOAD.
# The stdin read stays the fallback for the registered standalone path, so this hook still works
# exactly as before when invoked on its own.
$rawPayload = if ($env:CODAI_HOOK_PAYLOAD) { $env:CODAI_HOOK_PAYLOAD } else { ([Console]::In.ReadToEnd()) }
try { $payload = $rawPayload | ConvertFrom-Json } catch { exit 0 }

$ev = "$($payload.hook_event_name)"
$tool = "$($payload.tool_name)$($payload.toolName)$($payload.tool)$($payload.name)"
$session = "$($payload.session_id)"
$cwd = "$($payload.cwd)"
# Taskbar-style project label: the workspace folder name, as VS Code shows it.
$project = if ($cwd) { Split-Path $cwd -Leaf } else { '' }

# The chat tab title is resolved by the detached worker (Get-ChatTitle in
# lib/copilot-signal-send.ps1): globbing ~80 workspaceStorage dirs inside the
# hook took 9-13 s under load (2026-10-12) and the hook was killed at 4 s.

# The hook must return in well under its 4 s budget even when vmui is down
# (measured: two blocking 2 s timeouts = 8.9 s, killed mid-turn). So the HTTP
# call is handed to a detached process and this script never waits on it.
$queue = [System.Collections.Generic.List[string]]::new()
function Send-Signal([string]$Method, [hashtable]$Body) {
    if ($Method -eq 'POST') { $Body = $Body + @{ project = $project; chat = '' } }
    $queue.Add(($Body + @{ _m = $Method } | ConvertTo-Json -Compress))
}
function Flush-Signals {
    if ($queue.Count -eq 0) { return }
    $envFile = 'E:\gh\vmui\.private\credentials.env'
    if (-not (Test-Path $envFile)) { return }
    $tmp = Join-Path $env:TEMP ("copilot-signal-{0}.json" -f [guid]::NewGuid())
    [IO.File]::WriteAllLines($tmp, $queue)
    $worker = Join-Path $PSScriptRoot 'lib\copilot-signal-send.ps1'
    # -WindowStyle Hidden still allocates a console (Windows Terminal flashes a window); WScript.Shell.Run 0 does not.
    $vbs = 'E:\gh\vmui\scripts\hidden-run.vbs'
    if (Test-Path $vbs) {
        Start-Process -FilePath wscript.exe -ArgumentList "`"$vbs`"", 'pwsh', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', "`"$worker`"", '-Queue', "`"$tmp`"", '-EnvFile', "`"$envFile`"" -WindowStyle Hidden | Out-Null
    } else {
        Start-Process -WindowStyle Hidden -FilePath pwsh -ArgumentList '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $worker, '-Queue', $tmp, '-EnvFile', $envFile | Out-Null
    }
}

switch -Regex ($ev) {
    '^preToolUse$|^PreToolUse$' {
        # An ask marker per session: cancelling is only needed while an ask is live. Without it every
        # tool call spawned a detached worker pwsh just to DELETE nothing (2026-10-12: ~1 300/day, CPU at 100 %).
        $askDir = Join-Path $HOME '.codai\signal-ask'
        $askMark = Join-Path $askDir (($session -replace '[^A-Za-z0-9_-]', '') + '.ask')
        if ($tool -match 'askQuestions') {
            $text = ''
            foreach ($c in $payload.tool_input, $payload.toolInput) {
                if ($c -and $c.questions) { $text = ($c.questions | ForEach-Object { $_.header } | Where-Object { $_ }) -join ' / '; break }
            }
            Send-Signal POST @{ event = 'ask'; text = $text; session = $session; source = 'copilot' }
            New-Item -ItemType Directory -Force -Path $askDir | Out-Null
            [IO.File]::WriteAllText($askMark, (Get-Date).ToString('o'))
        } elseif (Test-Path $askMark) {
            Send-Signal DELETE @{ session = $session }
            Remove-Item $askMark -Force
        }
    }
    '^Stop$|^stop$' {
        Remove-Item (Join-Path $HOME ('.codai\signal-ask\' + ($session -replace '[^A-Za-z0-9_-]', '') + '.ask')) -Force
        Send-Signal DELETE @{ session = $session }
        Send-Signal POST @{ event = 'done'; text = ''; session = $session; source = 'copilot' }
    }
}
Flush-Signals
exit 0
