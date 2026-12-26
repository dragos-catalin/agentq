# F2-agentq (2026-12-25, coordinator ba444d3f; ADR 0024): a pre-commit step that DEFERRED to the land gate is journaled
# with the sha it rode in.
# A repo's pre-commit may defer a step it cannot RUN in this process (os error 448, Windows RedirectionGuard on an agent's
# restricted token) - only a step the land gate re-runs on the exact tree (codai: prettier, the platform gates, turbo
# lint/typecheck/test; .husky/pre-commit since codai 1a0ae0bccac4). The hook appends one JSON line per deferral to
# `git rev-parse --git-path agentq-hook-deferrals.jsonl` ({at, step, reason, indexTree, files}). `agentq commit` reads the
# lines ITS commit wrote and journals `commit-hook-deferred {sha, tree, steps, files}` - a durable record on the sha,
# replacing the hand-written agentq notes of the one-off HUSKY=0 commits.
#   D1 one deferral -> one event with the committed sha and tree, the step and the file; and a printed line
#   D2 no deferral -> no event (and no line)
#   D3 lines that were already in the file before this commit (an earlier attempt) are never attributed to it
#   D4 a commit the hook REFUSES (exit 1 after writing a deferral) journals no deferral; the next commit does not inherit it
#   D5 two deferred steps in one commit -> ONE event naming both, in order
param([string]$Aq = (Join-Path $PSScriptRoot '..\bin\agentq.ps1'))
$ErrorActionPreference = 'Stop'
$Aq = (Resolve-Path $Aq).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("aqchd-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
$env:AGENTQ_HOME = Join-Path $tmp 'coord'
$env:CODAI_WT_ROOT = Join-Path $tmp 'wt'
$env:AGENTQ_NO_SIGNAL = '1'; $env:AGENTQ_NO_REGISTRY = '1'; $env:AGENTQ_NO_ENV_COPY = '1'
$env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@t'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@t'
foreach ($v in 'HUSKY', 'SKIP_HOOKS') { Remove-Item "Env:\$v" -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Force $tmp | Out-Null
$cfg = Join-Path $tmp 'cfg.json'
'{"taskSlotsPerRepo":3,"taskSlotsMachine":5,"minFreeCommitGB":0,"sharedCloneMode":"off"}' | Set-Content $cfg
$env:AGENTQ_CONFIG = $cfg
$fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { Write-Host "PASS $name" } else { Write-Host "FAIL $name $detail" -ForegroundColor Red; $script:fail++ } }

$repo = Join-Path $tmp 'repo'
git init -q -b main $repo
[IO.File]::WriteAllText("$repo\a.txt", "a`n"); [IO.File]::WriteAllText("$repo\b.txt", "b`n")
git -C $repo add -A; git -C $repo commit -qm init
$hook = "$repo\.git\hooks\pre-commit"
# The hook's behaviour comes from a control file, so each case sets it without rewriting the hook (LF only: a CRLF
# shebang/sh script fails under Git for Windows). DEFER=<steps, space-separated> writes one line per step; RC=<n> exits n.
$ctl = Join-Path $tmp 'hook.ctl'
$hookBody = @'
#!/bin/sh
. "$HOOK_CTL"
f=$(git rev-parse --git-path agentq-hook-deferrals.jsonl)
t=$(git write-tree)
for s in $DEFER; do
  printf '{"at":"2026-12-25T00:00:00Z","step":"%s","reason":"could not run in this process (os error 448)","indexTree":"%s","files":["a.txt"]}\n' "$s" "$t" >> "$f"
done
exit "${RC:-0}"
'@
[IO.File]::WriteAllText($hook, ($hookBody -replace "`r`n", "`n"))
$env:HOOK_CTL = ($ctl -replace '\\', '/')
function Set-Hook([string]$defer, [int]$rc = 0) { [IO.File]::WriteAllText($ctl, "DEFER='$defer'`nRC=$rc`n") }
function Journal { @(Get-Content (Join-Path $env:AGENTQ_HOME 'journal.jsonl') -ErrorAction SilentlyContinue | ForEach-Object { try { $_ | ConvertFrom-Json -DateKind String } catch { $null } } | Where-Object { $_ }) }
function Deferred([string]$sha) { @(Journal | Where-Object { $_.event -eq 'commit-hook-deferred' -and (-not $sha -or "$($_.sha)" -eq $sha) }) }
function Commit([string]$session, [string]$file, [string]$text) {
  [IO.File]::WriteAllText("$repo\$file", $text)
  $env:AGENTQ_SESSION = $session
  Push-Location $repo
  try { $o = @(& pwsh -NoProfile -File $Aq commit -Purpose "hook-deferred $session" -Message "test: $session" -Paths $file -NoPush 2>&1 | ForEach-Object { "$_" }) -join "`n"; $c = $LASTEXITCODE }
  finally { Pop-Location }
  [pscustomobject]@{ out = $o; code = $c; sha = "$(& git -C $repo rev-parse --short HEAD)".Trim(); tree = "$(& git -C $repo rev-parse 'HEAD^{tree}')".Trim() }
}

try {
  # D1
  Set-Hook 'prettier'
  $r1 = Commit 'agent-d1' 'a.txt' "a1`n"
  Check 'D1 the commit succeeds' ($r1.code -eq 0 -and $r1.out -match 'committed') "exit=$($r1.code)`n$($r1.out)"
  $e1 = @(Deferred $r1.sha)
  Check 'D1 one commit-hook-deferred event carries the committed sha' ($e1.Count -eq 1) "events=$($e1.Count) all=$(@(Deferred '').Count)"
  if ($e1.Count) {
    Check 'D1 the event names the step' (@($e1[0].steps) -join ',' -eq 'prettier') "steps=$(@($e1[0].steps) -join ',')"
    Check 'D1 the event names the file' (@($e1[0].files) -contains 'a.txt') "files=$(@($e1[0].files) -join ',')"
    Check 'D1 the event carries the commit tree, and the hook saw that same tree' ("$($e1[0].tree)" -eq $r1.tree -and "$($e1[0].treeMatch)" -eq 'True') "tree=$($e1[0].tree) want=$($r1.tree) treeMatch=$($e1[0].treeMatch)"
  }
  Check 'D1 the deferral is printed with the sha' ($r1.out -match "DEFERRED[^\n]*prettier" -and $r1.out -match [regex]::Escape($r1.sha)) $r1.out

  # D2
  Set-Hook ''
  $r2 = Commit 'agent-d2' 'b.txt' "b1`n"
  Check 'D2 the commit succeeds' ($r2.code -eq 0) "exit=$($r2.code)`n$($r2.out)"
  Check 'D2 no deferral -> no event' (@(Deferred $r2.sha).Count -eq 0) "events for $($r2.sha): $(@(Deferred $r2.sha).Count)"
  Check 'D2 and no DEFERRED line' ($r2.out -notmatch 'DEFERRED') $r2.out

  # D3: the file already holds D1's line (and an unrelated stale one); this commit writes none
  $df = Join-Path $repo '.git\agentq-hook-deferrals.jsonl'
  Add-Content -LiteralPath $df -Value '{"at":"2026-12-24T00:00:00Z","step":"lint","reason":"stale","indexTree":"0000","files":["x"]}'
  Set-Hook ''
  $r3 = Commit 'agent-d3' 'a.txt' "a3`n"
  Check 'D3 the commit succeeds' ($r3.code -eq 0) "exit=$($r3.code)`n$($r3.out)"
  Check 'D3 lines from before this commit are not attributed to it' (@(Deferred $r3.sha).Count -eq 0) "events for $($r3.sha): $(@(Deferred $r3.sha).Count)"

  # D4: the hook writes a deferral, then refuses the commit
  Set-Hook 'typecheck+test' 1
  $before4 = @(Deferred '').Count
  $r4 = Commit 'agent-d4' 'b.txt' "b4`n"
  Check 'D4 the refused commit fails' ($r4.code -ne 0) "exit=$($r4.code)"
  Check 'D4 a refused commit journals no deferral' (@(Deferred '').Count -eq $before4) "events $before4 -> $(@(Deferred '').Count)"
  Set-Hook ''
  $r4b = Commit 'agent-d4b' 'b.txt' "b4b`n"
  Check 'D4 the next commit succeeds' ($r4b.code -eq 0) "exit=$($r4b.code)`n$($r4b.out)"
  Check 'D4 and does not inherit the refused attempt''s deferral' (@(Deferred $r4b.sha).Count -eq 0) "events for $($r4b.sha): $(@(Deferred $r4b.sha).Count)"

  # D5
  Set-Hook 'prettier lint'
  $r5 = Commit 'agent-d5' 'a.txt' "a5`n"
  $e5 = @(Deferred $r5.sha)
  Check 'D5 two deferred steps -> ONE event' ($r5.code -eq 0 -and $e5.Count -eq 1) "exit=$($r5.code) events=$($e5.Count)"
  if ($e5.Count) { Check 'D5 it names both steps, in order' ((@($e5[0].steps) -join ',') -eq 'prettier,lint') "steps=$(@($e5[0].steps) -join ',')" }
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fail) { Write-Host "$fail FAILED" -ForegroundColor Red; exit 1 }
Write-Host 'ALL OK'
