<#
capture-handoff.ps1 — Stop hook: save every ready-to-paste "next chat" prompt an agent leaves.

Reads the Stop payload on stdin (VS Code: transcript_path; Copilot CLI / Claude: response fields), takes the
LAST assistant message, and when it mentions a handoff / new chat AND contains fenced prompt blocks, writes
portable blocks to ~/.codai/prompts/spool/<sha>.json. A next-chat prompt containing session-local paths is
blocked until those paths are replaced by verified repository snapshots or self-contained context. The guard
performs only local file I/O; the existing uploader drains portable prompts separately. Exit 0; stdout is a
Stop decision only for an invalid handoff.

Installed to ~/.copilot/hooks by scripts/ops/prompts/install.ps1 and registered in codai-hooks.json "Stop".
#>
$ErrorActionPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
try {
  # Raw UTF-8 bytes: [Console]::In decodes with the OEM code page on Windows and folds ă/ț/— to ASCII.
  # 2026-12-01 (owner ticket 2026-12-01T00:47Z): when hook-stop.ps1 runs this hook IN-PROCESS,
# stdin is already consumed by the multiplexer, which passes the payload through CODAI_HOOK_PAYLOAD.
# The stdin read stays the fallback for the registered standalone path, so this hook still works
# exactly as before when invoked on its own.
$rawPayload = if ($env:CODAI_HOOK_PAYLOAD) { $env:CODAI_HOOK_PAYLOAD } else { ([IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false)).ReadToEnd()) }
$payload = $rawPayload | ConvertFrom-Json
} catch { exit 0 }
if (-not $payload) { exit 0 }

$text = ''
foreach ($p in 'assistant_response', 'response', 'lastMessage', 'message') {
  if ($payload.PSObject.Properties.Name -contains $p -and $payload.$p) { $text = "$($payload.$p)"; break }
}
$sessionId = "$($payload.session_id)"
$cwd = "$($payload.cwd)"
if (-not $text -and $payload.transcript_path -and (Test-Path $payload.transcript_path)) {
  # 2026-11-20: ConvertFrom-Json on 80 lines took 5+ s under load and hit the 5 s timeout on every Stop.
  # Only a reply with a fenced block can be a handoff, so check the raw tail first, then parse one line.
  $tail = @(Get-Content $payload.transcript_path -Tail 80 -Encoding utf8)
  if (-not ($tail -match '```|~~~')) { exit 0 }
  $lastRaw = $tail | Where-Object { $_ -match '"type"\s*:\s*"assistant\.message"' } | Select-Object -Last 1
  if (-not $lastRaw) { $lastRaw = $tail | Where-Object { $_ -match '"role"\s*:\s*"assistant"' } | Select-Object -Last 1 }
  $lines = @(if ($lastRaw) { try { $lastRaw | ConvertFrom-Json } catch { } })
  $last = $lines | Where-Object { $_.type -eq 'assistant.message' } | Select-Object -Last 1
  if ($last) {
    $c = $last.data.content
    $text = if ($c -is [string]) { $c } else { ($c | ForEach-Object { if ($_ -is [string]) { $_ } elseif ($_.text) { $_.text } }) -join "`n" }
  }
  if (-not $text) {
    $last = $lines | Where-Object { $_.role -eq 'assistant' } | Select-Object -Last 1
    if ($last) { $text = if ($last.content -is [string]) { $last.content } else { ($last.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join "`n" } }
  }
}
if (-not $text) { exit 0 }

# Fold Romanian diacritics (plus the two cedilla forms) to ASCII by CODE POINT,
# the same set user-prompt-resume.ps1 and nudge-parallel.ps1 fold: a .ps1 read as
# ANSI would mangle a literal diacritic inside a character class and the pattern
# would match NOTHING, which is how this hook would silently stop capturing.
# 2026-11-29 (verified on every spelling: continua/continuă/continuam/continuați/
# reluam/reluăm give identical verdicts folded or not -- the change removes the
# hazard, it does not change behaviour today).
function ConvertTo-Folded([string]$s) {
  $s = $s.ToLowerInvariant()
  $s = $s -replace [string][char]0x0103, 'a'   # a-breve
  $s = $s -replace [string][char]0x00e2, 'a'   # a-circumflex
  $s = $s -replace [string][char]0x00ee, 'i'   # i-circumflex
  $s = $s -replace [string][char]0x0219, 's'   # s-comma
  $s = $s -replace [string][char]0x015f, 's'   # s-cedilla
  $s = $s -replace [string][char]0x021b, 't'   # t-comma
  $s = $s -replace [string][char]0x0163, 't'   # t-cedilla
  $s
}

$mention = '(?i)\bhand-?off\b|\bhandoff-ul\b|\b(fresh|new|separate|next) (chat|conversation)\b|\b(chat|conversa[țt]ie|sesiune) nou[ăa]?\b|\bnoua (conversa[țt]ie|sesiune)\b|ready-to-paste|\bprompt(ul)? pentru\b'
$blocks = [regex]::Matches($text, '(?ms)^[ \t]*(?<fence>`{3,}|~{3,})[ \t]*(?:text|plaintext|prompt)?[ \t]*\r?\n(?<body>.*?)\r?\n[ \t]*\k<fence>[ \t]*$')
if ($blocks.Count -eq 0) { exit 0 }
# Some Goal endings ship only a ready-to-paste `Continue ... /memories/session/...`
# block, without saying "new chat" outside it (the captured 2026-11-16 incident).
$isHandoff = $text -match $mention
if (-not $isHandoff) {
  foreach ($m in $blocks) {
    $body = ConvertTo-Folded $m.Groups['body'].Value.Trim()
    if ($body -match '(?is)^(?:continua(?:m|ti)?|continue|resume|reia|reluam)\b' -and
        $body -match '/memories/(?:repo|session)/[^\s`"<>]+') { $isHandoff = $true; break }
  }
}
if (-not $isHandoff) { exit 0 }

# The capture is also a portability gate. A successful session-memory write
# does NOT make that path readable by the next chat. Publish ONLY the notes
# explicitly referenced by this handoff, from this exact transcript's scope.
$references = @($blocks | ForEach-Object {
  [regex]::Matches($_.Groups['body'].Value, '/memories/session/[^\s`"<>]+') | ForEach-Object {
    $_.Value.TrimEnd([char[]]'),;:!?')
  }
} | Sort-Object -Unique)
if ($references.Count -gt 0) {
  $mapping = @(); $problems = @()
  function Assert-PlainMemoryPath([string]$Path, [string]$Root) {
    $full = [IO.Path]::GetFullPath($Path)
    $base = [IO.Path]::GetFullPath($Root).TrimEnd([char[]]'\/')
    if (-not $full.StartsWith($base + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Memory path leaves the source workspace'
    }
    $probe = $base
    if (([IO.File]::GetAttributes($probe) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Memory link is not allowed' }
    foreach ($part in $full.Substring($base.Length + 1).Split([char[]]'\/')) {
      $probe = Join-Path $probe $part
      if ([IO.File]::Exists($probe) -or [IO.Directory]::Exists($probe)) {
        if (([IO.File]::GetAttributes($probe) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Memory link is not allowed' }
      }
    }
    return $full
  }
  function Get-MemoryHash([byte[]]$Bytes) {
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return -join ($hash.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') }) }
    finally { $hash.Dispose() }
  }
  try {
    if ($references.Count -gt 8) { throw 'Too many session notes in one handoff; save one repository handoff note' }
    if (-not $payload.transcript_path) { throw 'The source transcript is required to resolve session memory' }
    $transcript = [IO.Path]::GetFullPath([string]$payload.transcript_path)
    $transcripts = Split-Path $transcript -Parent
    $copilot = Split-Path $transcripts -Parent
    $workspaceStore = Split-Path $copilot -Parent
    $sourceId = [IO.Path]::GetFileNameWithoutExtension($transcript)
    $parsedId = [guid]::Empty
    if ((Split-Path $transcripts -Leaf) -ne 'transcripts' -or
        (Split-Path $copilot -Leaf) -ne 'GitHub.copilot-chat' -or
        -not [guid]::TryParse($sourceId, [ref]$parsedId) -or
        -not [IO.File]::Exists((Join-Path $workspaceStore 'workspace.json'))) { throw 'Unrecognized native memory workspace' }
    if ($sessionId -and $sessionId -ne $sourceId) { throw 'Session identity does not match the source transcript' }
    $scope = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sourceId)).TrimEnd('=')
    $memoryRoot = Join-Path $copilot 'memory-tool/memories'
    foreach ($virtual in $references) {
      try {
        $relative = $virtual.Substring('/memories/session/'.Length)
        $parts = @($relative.Split('/'))
        if (-not $relative -or $relative -match '[\\:%\x00-\x1f]' -or
            @($parts | Where-Object { -not $_ -or $_ -in '.', '..' -or $_ -match '^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)' -or $_.EndsWith('.') -or $_.EndsWith(' ') -or $_.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 }).Count) {
          throw 'Unsafe virtual memory path'
        }
        $sourcePath = Assert-PlainMemoryPath (Join-Path (Join-Path $memoryRoot $scope) ($relative -replace '/', [IO.Path]::DirectorySeparatorChar)) $memoryRoot
        $stream = [IO.File]::Open($sourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
          if ($stream.Length -gt 1048576) { throw 'Session note exceeds 1 MiB; prepare a smaller repository handoff' }
          $buffer = [IO.MemoryStream]::new()
          try { $stream.CopyTo($buffer); $bytes = $buffer.ToArray() } finally { $buffer.Dispose() }
        } finally { $stream.Dispose() }
        $digest = Get-MemoryHash $bytes
        $folder = $sourceId.Substring(0, 8) + '-' + $digest.Substring(0, 16)
        $repoRelative = 'repo/handoffs/' + $folder + '/' + $relative
        $snapshot = Assert-PlainMemoryPath (Join-Path $memoryRoot ($repoRelative -replace '/', [IO.Path]::DirectorySeparatorChar)) $memoryRoot
        [void][IO.Directory]::CreateDirectory((Split-Path $snapshot -Parent))
        if (-not [IO.File]::Exists($snapshot)) {
          try {
            $dest = [IO.File]::Open($snapshot, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try { $dest.Write($bytes, 0, $bytes.Length) } finally { $dest.Dispose() }
          } catch [IO.IOException] { if (-not [IO.File]::Exists($snapshot)) { throw } }
        }
        if ((Get-MemoryHash ([IO.File]::ReadAllBytes($snapshot))) -ne $digest) { throw 'Existing repository snapshot differs; never overwrite it' }
        $mapping += [ordered]@{ session_path = $virtual; repository_path = '/memories/' + $repoRelative; sha256 = $digest }
      } catch { $problems += "$virtual : $($_.Exception.Message)" }
    }
  } catch { $problems += $_.Exception.Message }
  $reason = 'The ready-to-paste handoff contains /memories/session/ paths. A NEW chat cannot read another session scope. '
  if ($mapping.Count) {
    $reason += 'The exact referenced note bytes were saved and read-back verified as immutable REPOSITORY snapshots: ' + (ConvertTo-Json -InputObject @($mapping) -Compress -Depth 5) + '. '
    $reason += 'Read those snapshots with the memory tool and replace the session paths in the next-chat prompt with the verified repository_path values. '
  }
  if ($problems.Count) {
    $reason += 'Some source notes could not be exported: ' + ($problems -join '; ') + '. Save a repository handoff note from facts actually available in this conversation, verify it with memory view, and reference its real path; never invent missing note contents. '
  }
  $reason += 'Change only the handoff/context transfer. Do not restart finished work, duplicate watchers, stop jobs, or change permissions. Remove every session-note file path from the next-chat prompt, including negated examples; inline the required context if repository memory is unavailable.'
  [Console]::Out.WriteLine((@{ decision = 'block'; reason = $reason } | ConvertTo-Json -Compress -Depth 6))
  exit 0
}

$source = if ($payload.transcript_path -and "$($payload.transcript_path)" -match 'Code') { 'vscode' } else { 'cli' }
$repo = if ($cwd) { Split-Path $cwd -Leaf } else { '' }
$spool = Join-Path $HOME '.codai\prompts\spool'
New-Item -ItemType Directory -Force -Path $spool | Out-Null
$sha = [Security.Cryptography.SHA256]::Create()
$utf8 = [Text.UTF8Encoding]::new($false)
foreach ($m in $blocks) {
  $body = $m.Groups['body'].Value.Trim()
  if ($body.Length -lt 40) { continue }
  $norm = ($body -replace "`r`n", "`n") -replace '[ \t]+(?=\n|$)', ''
  $h = -join ($sha.ComputeHash($utf8.GetBytes($norm)) | ForEach-Object { $_.ToString('x2') })
  $file = Join-Path $spool "$($h.Substring(0, 24)).json"
  if (Test-Path $file) { continue }
  $item = [ordered]@{
    prompt = $norm
    source = $source
    repo   = $repo
    origin = [ordered]@{ session_id = $sessionId; cwd = $cwd; captured_at = [DateTime]::UtcNow.ToString('o'); via = 'stop-hook' }
  }
  [IO.File]::WriteAllText($file, ($item | ConvertTo-Json -Depth 5), $utf8)
}
# Mirror the same ready-to-paste prompt into the workspace's REPOSITORY handoff folder.
# The spool feeds ai.codai.ro, and /memories/session/ dies with the chat: neither is readable
# by the next conversation, which then reports that no handoff exists (owner 2026-11-24).
# Fail-open: this must never stop a turn from ending.
try {
  if ($payload.transcript_path) {
    $copilotDir = Split-Path (Split-Path ([IO.Path]::GetFullPath([string]$payload.transcript_path)) -Parent) -Parent
    if ((Split-Path $copilotDir -Leaf) -eq 'GitHub.copilot-chat') {
      $noteDir = Join-Path $copilotDir 'memory-tool\memories\repo\handoffs'
      New-Item -ItemType Directory -Force -Path $noteDir | Out-Null
      $sid = [IO.Path]::GetFileNameWithoutExtension([string]$payload.transcript_path)
      $note = Join-Path $noteDir ("$(Get-Date -Format 'yyyy-MM-dd')-auto-handoff-$($sid.Substring(0, [Math]::Min(8, $sid.Length))).md")
      $parts = @("# Handoff auto-capturat - $repo ($(Get-Date -Format 'yyyy-MM-dd'))", '',
        'Scris automat de hook-ul Stop `capture-handoff.ps1` din transcriptul sesiunii precedente.',
        'E brut (promptul ready-to-paste emis atunci), nu o notă revizuită: caută în `repo/handoffs/`',
        'o notă scrisă de agent pentru același subiect și folosește-o pe aceea dacă există.', '')
      foreach ($m in $blocks) {
        $body = $m.Groups['body'].Value.Trim()
        if ($body.Length -lt 40) { continue }
        $fence = if ($body -match '```') { '````' } else { '```' }
        # Parentheses matter: in PowerShell `,` binds tighter than `+`, so
        # @($fence + 'text', $body, …) concatenates the whole array onto one line.
        $parts += @(($fence + 'text'), $body, $fence, '')
      }
      if ($parts.Count -gt 6) {
        # 2026-12-01 (A3, owner): the auto-handoff note must ALWAYS name the repository's
        # OPEN tracker ids, so the next chat does not have to rediscover what is left.
        # It reuses the classifier's own reader (ONE implementation of "what counts as
        # open"); the unified index is ~10.9 MB, read only when a handoff is actually
        # captured, and every failure is swallowed -- a note must never stop a turn.
        try {
          $libPath = Join-Path $PSScriptRoot 'lib\StopClassifier.psm1'
          if ((Test-Path $libPath) -and -not (Get-Command Get-RepoOpenTrackerIds -ErrorAction SilentlyContinue)) {
            Import-Module $libPath -Force -ErrorAction SilentlyContinue
          }
          if ((Get-Command Get-RepoOpenTrackerIds -ErrorAction SilentlyContinue) -and $cwd) {
            $trk = @(Get-RepoOpenTrackerIds -RepoRoot $cwd)
            if ($trk.Count -gt 0) {
              $parts += @('## Trackere deschise in acest repo', '',
                (($trk | ForEach-Object { "- $($_.Id): $($_.Open) deschise ($($_.File))" }) -join "`n"), '')
            }
          }
        }
        catch { }
        [IO.File]::WriteAllText($note, (($parts -join "`n").TrimEnd() + "`n"), $utf8)
      }
    }
  }
} catch { }
# Kick the uploader without waiting (hidden, detached). The scheduled task drains anything this misses.
$up = Join-Path $PSScriptRoot 'prompts-upload.ps1'
if (Test-Path $up) {
  Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $up, '-Once') -WindowStyle Hidden | Out-Null
}
exit 0
