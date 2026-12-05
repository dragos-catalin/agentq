<#
.SYNOPSIS
  PostToolUse: after an edit, structurally validate the file that was just written and tell the
  agent AT ONCE if it no longer parses.

.DESCRIPTION
  Why (owner report 2026-12-01, "multi-hunk patches corrupted files in the past"): measured the
  same day, the CURRENT apply_patch is correct - a 3-hunk patch on a 12-line file applied every
  hunk in place, and a patch on a CRLF file preserved all 3 CRs (the EOL normalisation recorded on
  2026-11-23 no longer reproduces). The surviving cause is the one recorded on 2026-11-26: the
  PostToolUse FORMATTER (post-create-format.ps1, prettier) rewrites the file on disk after an edit,
  so a LATER edit can be computed against a stale buffer and land at the wrong offset. A corrupted
  file that still "looks fine" is then trusted for many turns.

  This hook cannot fix the client's buffer, so it does the next best thing: it makes the corruption
  LOUD in the same turn. It validates with the exact parser for the extension (PowerShell AST,
  JSON) and adds ONE universal check - a write that claims content but leaves a 0-byte file (the
  silent no-op recorded in the same memory note).

  Never blocks, never fails a tool call: any error exits 0 with no output.
  Output: hookSpecificOutput.additionalContext (the shape big-output-nudge.ps1 uses, VERIFIED
  delivered by this harness). Fire proof: ~/codai/hook-fires.log.
#>
$ErrorActionPreference = 'Continue'

function Get-PatchTarget($Ti) {
    if (-not $Ti) { return '' }
    foreach ($k in 'patch', 'input', 'patchText', 'patch_text') {
        if ($Ti.PSObject.Properties.Name -contains $k -and "$($Ti.$k)") {
            $m = [regex]::Match("$($Ti.$k)", '(?m)^\*\*\* (?:Update|Add) File:\s*(.+?)\s*$')
            if ($m.Success) { return $m.Groups[1].Value }
        }
    }
    return ''
}

function Test-InputHasContent($Ti) {
    if (-not $Ti) { return $false }
    foreach ($k in 'content', 'fileText', 'file_text', 'newString', 'new_str', 'patch') {
        if ($Ti.PSObject.Properties.Name -contains $k -and "$($Ti.$k)".Length -gt 0) { return $true }
    }
    return $false
}

try {
    # $global:CodaiHookPayload: set by the hook-post.ps1 dispatcher, which has already consumed the OS
    # stdin and whose payloads (apply_patch) can exceed the 32 767-char limit of an environment value.
    $raw = if ($global:CodaiHookPayload) { $global:CodaiHookPayload } elseif ($env:CODAI_HOOK_PAYLOAD) { $env:CODAI_HOOK_PAYLOAD } else {
        $r = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.UTF8Encoding]::new($false, $true), $true)
        try { $r.ReadToEnd() } finally { $r.Dispose() }
    }
    if (-not $raw) { exit 0 }
    $p = $raw | ConvertFrom-Json
    if (-not $p) { exit 0 }

    $tool = "$($p.tool_name)$($p.toolName)"
    if ($tool -notmatch '(?i)^(create_file|apply_patch|edit_notebook_file)$') { exit 0 }

    $fireLog = Join-Path $HOME '.codai\hook-fires.log'
    if ((Test-Path $fireLog) -and (Get-Item $fireLog).Length -gt 200KB) { Remove-Item $fireLog -ErrorAction SilentlyContinue }
    "$((Get-Date).ToString('o')) postToolUse $tool" | Add-Content -Path $fireLog -ErrorAction SilentlyContinue

    $ti = $p.tool_input; if ($null -eq $ti) { $ti = $p.toolInput }
    $path = ''
    if ($ti) {
        foreach ($k in 'filePath', 'path', 'file_path', 'filename') {
            if ($ti.PSObject.Properties.Name -contains $k -and $ti.$k) { $path = "$($ti.$k)"; break }
        }
        # apply_patch may carry the path inside the patch text instead.
        if (-not $path) { $path = (Get-PatchTarget $ti) }
    }
    if (-not $path) { exit 0 }
    try { $path = [IO.Path]::GetFullPath($path) } catch { exit 0 }
    if (-not [IO.File]::Exists($path)) { exit 0 }

    $ext = [IO.Path]::GetExtension($path).ToLowerInvariant()
    $err = ''

    $len = (Get-Item -LiteralPath $path).Length
    if ($len -eq 0 -and $ti -and (Test-InputHasContent $ti)) {
        $err = 'the file is 0 bytes although the edit carried content - the write was a silent no-op'
    }

    if (-not $err -and $ext -in '.ps1', '.psm1', '.psd1') {
        $tk = $null; $pe = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tk, [ref]$pe)
        if (@($pe).Count -gt 0) { $err = "PowerShell does not parse - L$($pe[0].Extent.StartLineNumber): $($pe[0].Message)" }
    }
    elseif (-not $err -and $ext -eq '.json') {
        try { $null = [IO.File]::ReadAllText($path) | ConvertFrom-Json }
        catch { $err = "JSON does not parse - $($_.Exception.Message)" }
    }

    if (-not $err) { exit 0 }

    $msg = "post-edit-verify: $path is structurally BROKEN after this edit ($err). Re-read the file, verify the region you changed, and prefer a whole-file rewrite (create_file) over another surgical patch - a patch computed against a stale buffer is the known cause (the PostToolUse formatter rewrites the file after each edit)."
    [Console]::Error.WriteLine($msg)
    @{ hookSpecificOutput = @{ hookEventName = 'PostToolUse'; additionalContext = $msg } } | ConvertTo-Json -Compress -Depth 4
}
catch { }
exit 0
