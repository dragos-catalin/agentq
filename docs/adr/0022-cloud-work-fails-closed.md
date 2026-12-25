# ADR 0022: cloud work fails closed - a cloud verdict needs its evidence, and cloud work never silently runs here

Status: accepted (coordinator ba444d3f, 2026-12-25: "a cloud gate run whose evidence lacks its final verdict line is
NOT a PASS, whatever the exit code"; F1 + F2 "the FIRST item of the post-install batch, red tests first"; "an explicit
`-Where cloud` must fail closed whenever cloud is down, whatever cloudStrict says"; cloudStrictReason "stays in the
post-install batch"). Amends the cloud circuit breaker (`cloud-down`, 2026-10-17) and cloud strictness (2026-11-30)
in ps/bin/agentq.ps1; complements codai's F3 (67b9d97d, scripts/ci/cloud-gate-verdict.mjs).

## Context

- **An exit code was taken for a verdict.** Run 20261225-101415-437f97 (EB1, ws-codai-b2) published result.json
  `exit: 0` while the log the bucket kept stopped INSIDE the build-perf step, with no `[devcloud] exit` trailer. The
  remote exit was genuine; the evidence was not complete. Over the 7 days to that date, 25 of 1711 exit-0 runs were
  cut the same way (~1.5 %), and one such run passed a land's pre-gate (codai 73bd9b5df020, 02:18Z).
  - Cause, in cloud/runner-agent.mjs: every flush fired its own log PUT without waiting for the previous one, so an
    older, slower upload could land after a newer one; the bucket takes one write per second per object; and a failed
    final PUT was swallowed (`.catch` -> log) while result.json was published anyway.
  - Two layers believed the exit: agentq-cloud.ps1 exited with `result.exit`, and codai's wrapper exited with
    agentq's own code (0) when the trailer was missing.
- **Cloud work ran here.** With a workspace marked down (`cloud-down`, 15 min) or a run that came back 4/64/65,
  agentq ran an EXPLICIT `-Where cloud` command on this machine unless cloudStrict was on. On 2026-12-25 11:34-11:36Z
  b0b362b5 and ec8bd0ea were placed locally this way, and the cloud script's own `git commit -qm pre` landed inside
  b0b362b5's slot (reverted by hand). The owner forbids heavy local compute in place of the pool, and a script written
  for a throwaway checkout is not safe in a live slot. During the GCP billing outage the same marker expired every
  15 min, so callers bounced between a failed cloud attempt and a local run.

## Decision

- **F2, the runner (the cause).** Log uploads run on ONE chain: at most one waits behind the one in flight, and each
  takes the log as it is when it starts, so a later upload always carries at least what an earlier one did. The final
  upload - the one with the runner's own `[devcloud] exit <n>`, which the runner never appends anything after - goes
  after all of them and is retried (4 attempts, 1.1 / 2.2 / 4.4 s apart). If it never lands, result.json says
  `logComplete: false`. spec/job.md documents both.
- **F1, the client (the guard).** agentq-cloud.ps1 counts a result.json `exit: 0` only when the log's LAST non-empty
  line is the runner's `[devcloud] exit 0` (`Test-CloudEvidenceComplete`). Otherwise it re-reads the log 3 x 2 s for a
  late upload (`Wait-CloudEvidenceComplete`), then exits **66** - evidence incomplete, re-run - with the journal row
  `cloud-evidence-incomplete` and the reason on the `cloud-fail` row. Never 0. A non-zero exit is not judged (it is
  not a pass either way).
- **66 is infra.** `Get-GateFailureKind` maps 66 to `infra` (no quarantine, the same gate re-runs): a lost upload is
  the machinery, never the topic. codai's wrapper (F3) already exits 66 with "cloud evidence incomplete ... re-run,
  this is not a failure of your change".
- **An explicit cloud placement never runs here.** `-Where cloud`, or `AGENTQ_WHERE=cloud` without `-Where`
  (`Test-ExplicitCloud`), never falls back to this machine, whatever cloudStrict says:
  - a workspace with an unexpired `cloud-down` record fails at once with exit 4 - no tool call, no local run, no
    bounce while the record lasts (placement `refused`);
  - a run the pool did not execute (4, 64, 65) exits with that code. A 64 is still remembered (`cloud-refused`): it is
    about the command, and the default placement keeps reading it.
  - The default placement (`cloudDefaultWhere: cloud`) and `-Where auto` keep the circuit breaker's local fallback
    unless cloudStrict is on; under cloudStrict a down workspace fails the default placement at once too, and `auto`
    still decides local or cloud on its own merits.
- **cloudStrictReason.** Config `cloudStrictReason` (one line) is printed with every fail-closed refusal
  (`Write-CloudFailClosed`, journal `cloud-failclosed` with `explicit`, `strict`, `exit`, `reason`).

## Consequences

- Until the runner change reaches the workspaces, about 1.5 % of cloud runs exit 66 and re-run: the price of failing
  closed. The runner reaches a workspace through VM metadata (`runner-agent`), pushed by the provisioner after this is
  on main; F1 and F3 hold until then.
- A caller that relied on an explicit `-Where cloud` silently becoming local now gets the cloud's exit code. codai's
  hooks (scripts/hooks/turbo-run.sh) fall back locally only on agentq's 2/3, so a down pool now fails their turbo step
  with 4 instead of running it here; `CODAI_HOOKS_WHERE=local` remains the deliberate, human choice.
- Contract changes, pinned by suites: suite `agentq cloud` case 9 moved the breaker's fallback checks to the default
  placement (where the fallback is still the contract) and added 9c/9d/9e for the explicit and strict refusals; case 12
  expects an explicit `-Where cloud` 64 to exit 64, not 0.

## Tests

- Suite `cloud evidence` (g): the exact 437f97 tail is incomplete; the trailer rules (last line, own line, matching
  exit, the cancel suffix, CRLF); the bounded re-read (a late upload that lands, one that never does, a failing read,
  no re-read for complete evidence); the wiring on the production text.
- Suite `land failure kind`: 66 is infra.
- test/runner-agent-fs.test.ts "runner-agent log evidence (F2)": a slower, older upload never lands last; a failed
  final upload is retried; one that never lands is `logComplete: false`. Red on the previous runner (the "bucket" kept
  a log without its last tick), green here - proven on node:test in a restricted process that cannot load vitest.
- Suite `agentq cloud` 9c/9d/9e and 12: red on the previous engine (8 checks: the explicit runs ran here, no reason
  printed), green here.
