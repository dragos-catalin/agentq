# Crash-proof user hooks (`ps/hooks`, `ps/tests`, `ps/bin`)

The hooks VS Code runs on **every turn** live in `~/.copilot/hooks` (+ `~/.copilot/bin`). This
directory is their source in this repo, installed by `ps/install.ps1`. They are the safety net that
keeps an agent from ending a turn with work outstanding, so a defect here is paid for by **every
session at once** — that has happened twice, and this file records what was learned.

## Round 15 — a dangling comma killed the hook for every session

`lib/StopClassifier.psm1` had a **trailing comma** before the closing `)` of a pattern list.
**PowerShell has NO trailing comma in an array literal** (measured: `@('a','b',)` = 1 parse error,
`@('a','b')` = 0). `Import-Module` then threw, and every turn of every session ended with
`stop-hook error: ParserError: Missing expression after ','`.

Three defences were added, because "fixed once" is not a property:

1. `test-no-permission-stop.ps1` **parses** the classifier before importing it and names file, line,
   column and message. A syntax error is now a red suite, not a live outage.
2. `no-permission-stop.ps1` loads the classifier in `try/catch` and **fails OPEN**: one line appended
   to `<stateDir>\classifier-load-error.txt`, a stderr diagnostic, `exit 0`. Allowing one turn is
   recoverable; erroring on every turn is not. The marker is the sentinel the mutation harness
   anchors on.
3. The weekly report (`bin/stop-miss-report-task.ps1`) counts those markers and fails the task if the
   module does not parse.

## Round 16 — `$PSScriptRoot` in a param DEFAULT is broken under PowerShell 5.1

Measured on this machine: with `[CmdletBinding()]`, Windows PowerShell 5.1 — the shell
`codai-hooks.json` registers (`"powershell"`) — leaves `$PSScriptRoot`/`$PSCommandPath` **EMPTY while
evaluating a param default**. A plain reference binds `''` silently; a cmdlet call in the default
(e.g. `[string]$X = (Join-Path $PSScriptRoot '..\x.ps1')`) **throws at bind time** and the script dies
before its first line. Without `[CmdletBinding()]` both work.

Found live: `session-start.ps1` never started its 12-hourly configuration audit, and
`test-no-permission-stop.ps1` could not be run under 5.1 at all — the suite that proves the hook was
never proved in the shell that runs it. **Rule: resolve it in the BODY.**

```powershell
if (-not $X) { $X = $PSScriptRoot }
```

`test-hook-hygiene.ps1` enforces the rule for `~/.copilot/hooks` **and** `~/.copilot/bin` (223
scripts) and has a `-SelfTest` that mutation-checks its own detector: without that, a detector which
silently stopped working would report `PASS 0 / 0` forever.

## Round 18 — a suite must never discard its own verdict

`test-no-permission-stop.ps1` had `if ($script:LastHookTimedOut) { return }` in its perf case. At
script scope a `return` ends the script with **exit code 0**, so it threw away every `$script:Fail`
recorded so far and skipped every case below. Measured: with `CODAI_HOOK_TEST_TIMEOUT_MS=1` the suite
exited 0 while its own case had just failed — which is how the mutation harness reported a **false
SURVIVED**, and how a real regression would hide on a loaded machine. The assertion is now skipped
with `if (-not $script:LastHookTimedOut) { ... }` and the suite continues.

## Invariants to keep

- **Fail open, leave a marker.** A hook must never be able to break a session it cannot classify.
  - The resident client `hookc` keeps only the guard's own answers: 0 (allow, or a JSON decision on stdout)
    and 2 (its deny).
  - Any other outcome is a host that did not decide: a missing guard, no temp file, USERPROFILE unset, out
    of memory, a crashed classic guard (exit 1), or a crashed script in the resident (which reports exit 1,
    never the deny code). Each one becomes exit 0, a stderr warning and one `hook-infra-error` journal line.
  - Why (2026-12-25): the Copilot app runtime denies the call on a preToolUse hook's ERROR exit (copilot
    1.0.57+). A fail-closed client would stop every app session at once after one broken install.
    Suite: `hookc infra`.
- **Verdicts are sacred.** A suite ends with `exit $(if ($script:Fail) { 1 } else { 0 })` and nothing
  may end it earlier with 0.
- **Mutation-check the check.** A green suite proves nothing on its own; every rule here has a mutant
  or a `-SelfTest` arm that goes red when the guard is removed.
- **Run it under `powershell.exe` too.** `pwsh` 7 accepting a script says nothing about the shell VS
  Code spawns; the config gate now runs the Stop suite under both.
- **Never pipe a git blob through PowerShell** for a content proof (re-encoding makes it lie): use
  `git hash-object --path <rel> -- <file>` against `git rev-parse origin/main:<rel>`.
- **No literal fence inside a double-quoted string.** In `"```text"` PowerShell reads a backtick,
  then `` `t `` (a TAB), then `ext`. Single-quote it (`'```text'`); the reason-rendering case proves it.

## Evidence (2026-11-30)

- Stop suite: **PASS 147 FAIL 0** under pwsh 7 and under Windows PowerShell 5.1.
- Mutation harness: **30/30 killed**, including the dangling comma and the fail-closed loader.
- Hygiene gate: `PASS 0 wildcard deletes, 0 param-default quirks, detector mutation-checked`.
- `session-start.ps1` starts its audit again (stub fixture marker + real audit lease).

## Round 22 — the askQuestions CLOSING STEP is enforced at the call (owner, 2026-11-30)

He reported the same thing twice: a round should end by offering him **the two options** — whether he
has anything to add, or _finish the work and the ticked ideas and stop after this turn_ — plus a box
where he types what else he has.

**Why it kept happening (measured):** the always-on rule files prescribe the opposite shape.
`~/.claude/rules/agent-behavior.md:61` says _"Never send a round without a free-form question, LAST
... (`type: 'text'`, or an option-less question with `allowFreeformInput: true`)"_ and
`~/.copilot/instructions/core.instructions.md:196` says _"An askQuestions round ALWAYS ends with a
free-form question"_. A fresh chat reads those, not the memory note that was already correct, so every
agent produced the bare text box. The product contract was right all along
(`packages/agent-core/spec/tools-v2.json`, `ask_user`).

**What this repo now enforces:** `ps/hooks/guard-tooluse.ps1` inspects the `askQuestions` payload on
the call, before the round is shown, and advises when the LAST question is not that checklist —
fewer than two options, no option that finishes and stops, `allowFreeformInput: false`, or the ideas
`multiSelect` left last. Advisory, never a deny; throttled to one reminder per session per 10 minutes.
`ps/tests/test-guard-ask-closing.ps1` (13 cases + a mutant; PASS on pwsh 7 and Windows PowerShell 5.1)
is the proof, and the config gate runs it.

**The rule text is FIXED (2026-11-30)** — with the owner's ticket the two files now carry the closing
checklist (see `~/.claude/rules/agent-behavior.md` §"Every round ends with the CLOSING CHECKLIST" and
`~/.copilot/instructions/core.instructions.md`); the wrong "free-form question, always last / option-less
question" wording is gone from both. The guard remains the enforcement layer.

**Two gate findings from the same day are worth remembering** — both were REAL and the land gate was
right to refuse the first attempt: a fail-open fixture that made its own `%TEMP%` root littered the
machine and broke `check-stop-suite-litter`'s pin of two roots (fixed by nesting the fixture in the
per-run state dir), and the live `session-start.ps1` announced _"the Kodwen gateway"_, a legacy-brand
string on a display surface.

## Round 23 — what the block told agents, and a DONE that handed the work back (owner, 2026-12-19)

One VS Code ending, reported by the owner with a screenshot, showed three defects.

**1. The block text was corrupted.** Five reasons in `lib/StopClassifier.psm1` (`status` twice,
`closure`, `prompt`, `handoff`) wrote ` ```text ` inside a **double-quoted** string, which PowerShell
reads as a literal backtick, a TAB and `ext`. Agents were told to ship a "fenced `<TAB>ext prompt" and
never saw the fence tag the classifier requires: `^\s*`, then the fence, then `\s*text\s*$`. Every such literal is
now single-quoted; the suite renders the reason of **every** kind and asserts no control character and
an intact ` ```text `, and a mutant that turns one back into a double-quoted string is killed.

**2. DONE accepted the user's own choice as the "next prompt".** He picked _integration + real
benchmark, 100 USD_ in `vscode_askQuestions`, no tool ran after the answer, and the turn closed
`Stare: INCHEIAT` with that very work as the fenced prompt: `kind=done`, allowed, because the contract
offered the prompt for "a deeper pass on this one". **Owner decision, same day:** the prompt beside DONE
is for OTHER subjects only, and a DONE after an **answered** askQuestions round with **no tool since**
is blocked as kind **`act`** (their answer is the instruction: do it now). `no-permission-stop.ps1`
reads the fact from the transcript: the ask's `toolCallId` from its `tool.execution_start`, its
`tool.execution_complete` (`success=false` = dismissed = no answer), and whether any
`tool.execution_start` follows it. A user who chose to stop or to wait is honoured with
`Status: BLOCKED - <that fact>`. A status-less ending after such a round (already blocked as `status`
at 3+ tool calls) now gets the `act` reason instead; nothing below that threshold is newly blocked.

**3. "No status line" was sometimes false.** Of the 88 `no status line` blocks in the six days before,
at least 5 carried a status-shaped line whose value the contract does not know (`Stare: PARȚIAL.`,
`STATUS: ÎN CURS — …`, `Stadiu: …`; the block log keeps a 200-character tail, so 5 is a floor), and
were told the line was missing, so the agent rewrote it and was blocked again. `Stadiu` is now a
status label, `in curs` is IN PROGRESS, and an unknown value is named in the reason. (The other 112
`status` blocks of that window were `DONE` without the prompt decision: the contract working as
designed, unchanged.)

Evidence: Stop suite **PASS 217 FAIL 0** under pwsh 7; under Windows PowerShell 5.1 every new case
passes, unit and end-to-end through `powershell.exe`. Mutation harness: **47/47 killed**, 9 of them new:
the `act` rule at both sites, the dismissed-ask and tool-after-the-answer facts, the flag plumbing, the
unknown-value note, `in curs`, `Stadiu`, and a fence turned back into a double-quoted string.

**4. The 5.1 run of the suite stopped half-way (fixed in the agentq consolidation, same day).** The
long-plan fixture appended 1,260 events with one `Add-Content -Encoding utf8` per event; under Windows
PowerShell 5.1 that threw `Stream was not readable` and ended the run there, identically on the
installed suite, so every case after it had never run in the engine VS Code launches the hooks with.
The suite now appends through `Add-TranscriptEvents` (one .NET `AppendAllText`, UTF-8 without BOM):
**PASS 217 FAIL 0 under both pwsh 7 and powershell.exe 5.1**.
