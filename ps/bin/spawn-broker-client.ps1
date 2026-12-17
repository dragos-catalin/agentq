# Spawn-broker client helper (ADR 0016). Dot-source or call Send-SpawnRequest:
#   $r = Send-SpawnRequest -Exe pwsh -Cmdline '-NoProfile -c "exit 7"' -Cwd E:\gh -PipeName codai-spawn
# Returns @{ ok; pid; exit; error }. One request per call (the broker serialises anyway).
function Send-SpawnRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [string]$Cmdline = '',
        [string]$Cwd = '',
        [bool]$Wait = $true,
        [string]$PipeName = 'codai-spawn',
        [int]$TimeoutMs = 300000
    )
    $client = $null
    try {
        $client = [IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [IO.Pipes.PipeDirection]::InOut)
        $client.Connect(5000)
        $writer = [IO.StreamWriter]::new($client)
        $writer.AutoFlush = $true
        $req = [ordered]@{ exe = $Exe; cmdline = $Cmdline; cwd = $Cwd; wait = $Wait } | ConvertTo-Json -Compress
        $writer.WriteLine($req)
        $reader = [IO.StreamReader]::new($client)
        $task = $reader.ReadLineAsync()
        if (-not $task.Wait($TimeoutMs)) { return @{ ok = $false; error = 'timeout waiting for the broker reply' } }
        $reply = $task.Result
        try { return ($reply | ConvertFrom-Json -AsHashtable) } catch { return @{ ok = $false; error = ('bad reply: ' + $reply) } }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message }
    } finally {
        try { if ($client) { $client.Dispose() } } catch { }
    }
}

function Test-SpawnBroker {
    [CmdletBinding()]
    param([string]$PipeName = 'codai-spawn', [int]$TimeoutMs = 3000)
    $r = Send-SpawnRequest -Exe 'cmd' -Cmdline '/d /c exit 0' -Wait $true -PipeName $PipeName -TimeoutMs $TimeoutMs
    if (-not $r.ok) { return $false }
    # ping keeps the check cheap when a caller only wants liveness
    return $true
}
