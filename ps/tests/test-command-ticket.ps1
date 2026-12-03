# Suite: the owner COMMAND-TICKET - the single override for a HARD destructive command in
# guard-tooluse.ps1 (object-storage delete / destructive SQL / force-push). Proves the hard block
# stands WITHOUT a ticket, and that a valid ticket whose -Match regex matches the EXACT command
# allows it. The mapping between the two is the whole feature, so the checks that matter are the
# negative ones; two mutation controls pin that a green run cannot be vacuous.
#
#   usage: test-command-ticket.ps1 [-Guard <path>] [-Lib <path>]
# Exit 0 = all pass, 1 = a check failed.
param(
  [string]$Guard = (Join-Path $PSScriptRoot '..\hooks\guard-tooluse.ps1'),
  [string]$Lib = (Join-Path $PSScriptRoot '..\hooks\lib\CommandTicket.ps1')
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path $Guard)) { $Guard = Join-Path $env:USERPROFILE '.copilot\hooks\guard-tooluse.ps1' }
if (-not (Test-Path $Lib)) { $Lib = Join-Path $env:USERPROFILE '.copilot\hooks\lib\CommandTicket.ps1' }
$Guard = (Resolve-Path $Guard).Path
$Lib = (Resolve-Path $Lib).Path
$fails = 0
function Check([string]$n, [bool]$ok, [string]$d = '') { if ($ok) { Write-Host "PASS $n" } else { Write-Host "FAIL $n $d"; $script:fails++ } }

# Isolated rules dir + coord dir: the guard (a child process) reads its command-ticket from
# CODAI_RULES_DIR and writes its allow-journal under AGENTQ_HOME, so the real ones stay untouched.
$root = Join-Path ([IO.Path]::GetTempPath()) ('ct-suite-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$rules = Join-Path $root 'rules'
$coord = Join-Path $root 'coord'
New-Item -ItemType Directory -Force $rules | Out-Null
New-Item -ItemType Directory -Force $coord | Out-Null
$env:CODAI_RULES_DIR = $rules
$env:AGENTQ_HOME = $coord
. $Lib
Initialize-CommandTicketKey -Dir $rules | Out-Null

function Hook([string]$g, [string]$command) {
  $p = @{ tool_name = 'run_in_terminal'; hook_event_name = 'PreToolUse'; tool_input = @{ command = $command; explanation = 'x'; goal = 'y'; mode = 'sync' } }
  $out = (($p | ConvertTo-Json -Compress) | pwsh -NoProfile -File $g 2>$null) -join ''
  [pscustomobject]@{ raw = $out; code = $LASTEXITCODE; json = $(try { $out | ConvertFrom-Json } catch { $null }) }
}
function Denied($r) { [bool]($r.raw -match '"permissionDecision":"deny"') }
function TicketFile { Join-Path $rules 'command-ticket.json' }
function Clear-Ticket { if (Test-Path (TicketFile)) { Remove-Item (TicketFile) -Force } }
# Write a ticket with an EXPLICIT window (for the expiry arm) but a real HMAC from the real key.
function Write-RawTicket([string]$issuedIso, [string]$expiresIso, [string[]]$match) {
  $secret = Get-CommandTicketSecret -Dir $rules
  $t = [ordered]@{ issued_at = $issuedIso; expires_at = $expiresIso; reason = 'suite-raw'; match = $match }
  $t.hmac = Get-CommandTicketHmac $secret (Get-CommandTicketCanonical ([pscustomobject]$t))
  [IO.File]::WriteAllText((TicketFile), ([pscustomobject]$t | ConvertTo-Json -Depth 4))
}

$del = 'gcloud storage ' + 'rm -r gs://dragun-bucket/prod/sc-d16-20261203-115634/'
$other = 'gcloud storage ' + 'rm -r gs://dragun-bucket/prod/SOMETHING-ELSE/'

# --- 1. no ticket: the hard block stands, and the denial is actionable ---------------------------
Clear-Ticket
$r = Hook $Guard $del
Check '1a no ticket: object-storage delete is HARD-denied' ((Denied $r) -and ($r.raw -match 'HARD block')) $r.raw
Check '1b no ticket: denial echoes the exact owner command' ($r.raw -match 'OWNER-ONLY' -and $r.raw.Contains($del)) $r.raw
Check '1c no ticket: denial points at the minting tool' ($r.raw -match 'command-ticket\.ps1')

# --- 2. a matching ticket allows it -------------------------------------------------------------
New-CommandTicket -Match ([regex]::Escape($del)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$r = Hook $Guard $del
Check '2a matching ticket: the same delete is ALLOWED (exit 0, no deny)' ((-not (Denied $r)) -and ($r.code -eq 0)) ("code=$($r.code) raw=$($r.raw)")
$jt = Get-ChildItem $root -Recurse -File -Filter 'command-ticket-uses.jsonl' -EA SilentlyContinue | Select-Object -First 1
Check '2b the allowed use is journalled (with the command)' ($null -ne $jt -and ((Get-Content $jt.FullName -Raw) -match '"cmd":')) ("found=" + $(if ($jt) { $jt.FullName } else { 'NONE' }))

# --- 3. a ticket for a DIFFERENT command does NOT cover this one --------------------------------
Clear-Ticket
New-CommandTicket -Match ([regex]::Escape($other)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$r = Hook $Guard $del
Check '3 a ticket for command B does not allow command A' (Denied $r) $r.raw

# --- 4. an EXPIRED ticket does not cover --------------------------------------------------------
$now = [DateTimeOffset]::UtcNow
Write-RawTicket ($now.AddHours(-2).ToString('o')) ($now.AddHours(-1).ToString('o')) @([regex]::Escape($del))
$r = Hook $Guard $del
Check '4 expired ticket: still HARD-denied' (Denied $r) $r.raw

# --- 5. a TAMPERED ticket (flipped HMAC) does not cover -----------------------------------------
Write-RawTicket ($now.ToString('o')) ($now.AddHours(1).ToString('o')) @([regex]::Escape($del))
$raw = Get-Content (TicketFile) -Raw
$raw2 = $raw -replace '"([0-9a-f]{64})"', ('"' + ('0' * 64) + '"')
[IO.File]::WriteAllText((TicketFile), $raw2)
$r = Hook $Guard $del
Check '5 tampered ticket (bad HMAC): still HARD-denied' (Denied $r) $r.raw

# --- 6. unrelated / soft commands are untouched -------------------------------------------------
Clear-Ticket
$r = Hook $Guard 'git log --oneline -3'
Check '6a unrelated command still passes with no ticket' (-not $r.raw) $r.raw
New-CommandTicket -Match ([regex]::Escape($del)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$r = Hook $Guard ('DELETE ' + 'FROM users WHERE id = 1;')
Check '6b a soft (WHERE) delete is unaffected by the mechanism' (-not (Denied $r)) $r.raw

# --- mutation controls: the checks above must be able to FAIL -----------------------------------
function Mutate([string]$from, [string]$to, [string]$tag) {
  $m = Join-Path $root ("mut-$tag.ps1")
  $src = [IO.File]::ReadAllText($Guard)
  $mut = $src.Replace($from, $to)
  if ($mut -eq $src) { Write-Host "FAIL mutation $tag did not apply ($from)"; $script:fails++; return }
  [IO.File]::WriteAllText($m, $mut, [Text.UTF8Encoding]::new($true))
  return $m
}
# M1: force the ticket query TRUE -> the no-ticket and wrong-command denials must break.
Clear-Ticket
$m1 = Mutate 'try { $covered = [bool](Test-CommandTicketCovers -Command $cmd -Reason $msg) } catch { $covered = $false }' '$covered = $true' 'm1'
if ($m1) {
  $r1 = Hook $m1 $del
  Check 'M1 forcing the query TRUE breaks the no-ticket HARD deny (checks 1a/3/4/5 are load-bearing)' (-not (Denied $r1)) $r1.raw
}
# M2: force the ticket query FALSE -> the matching-ticket ALLOW must break.
New-CommandTicket -Match ([regex]::Escape($del)) -Hours 1 -Reason 'suite' -Dir $rules | Out-Null
$m2 = Mutate 'try { $covered = [bool](Test-CommandTicketCovers -Command $cmd -Reason $msg) } catch { $covered = $false }' '$covered = $false' 'm2'
if ($m2) {
  $r2 = Hook $m2 $del
  Check 'M2 forcing the query FALSE breaks the matching-ticket ALLOW (check 2a is load-bearing)' (Denied $r2) $r2.raw
}

Remove-Item Env:CODAI_RULES_DIR -ErrorAction SilentlyContinue
Remove-Item Env:AGENTQ_HOME -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
if ($fails) { Write-Host "$fails FAILED"; exit 1 } else { Write-Host 'ALL PASS'; exit 0 }
