# ADR 0023: a gate verdict is credited only to the tree its evidence attests

Status: accepted (coordinator ba444d3f, 2026-12-25, P1 "land-gate soundness"). Amends ADR 0009 stage 0 (the land
pre-gate and the green ledger), ADR 0019 (a land pays one gate verdict per content) and the B5' push rule of
ADR 0017. Supersedes nothing.

## Context - the incident

codai, 2026-12-25. b0b362b5 landed `retention-budget-sweeps` (dde3a50ad9). The land's tree was 23f233c2: the topic
merged onto origin/main 22ec95153b. Everything below is VERIFIED from the slot's HEAD reflog
(`<gitdir>/worktrees/task-5/logs/HEAD`), the journal and the two build logs:

| Time (Z) | What happened |
|---|---|
| 15:34:18 | The pre-gate detached the LANDER'S OWN slot codai/task-5 onto its merge commit f3148d8807 (tree 23f233c2). |
| 15:34:25 | The lander itself, in a parallel tool call, checked out a new branch `conv-training-consent-guard` at origin/main in the same slot. |
| 15:34:27 | The gate started there. Its HEAD was main, so the wrapper's "land's own tree" came back blank and the cloud run attested main's tree 31dec912 (job 20261225-153500-baac9e, log line 22). |
| 15:36:52 | agentq's restore checked out `waitlist-leave-link` again - moving the lander's slot under it. |
| 15:36:54 | agentq journalled `land-pregate-ok tree=23f233c2`. |
| 15:37:23 | The in-queue gate was skipped on that credit (`land-gate-skipped-green`), and the push carried `AGENTQ_LAND_GREEN_TREE=23f233c2`. |

`.husky/pre-push` skips every gate it would run when `AGENTQ_LAND_GREEN_TREE` names the pushed tree: the cheap
gates, `gate-land.mjs --no-cheap`, `test:serial`, the bundle budget and `build-perf --built`. The push was stopped
only by the one check that does not trust the claim: a restricted process (os error 448) cannot run
`build-perf --fast`, so the hook asks `cloud-gate-verdict.mjs verify` for a PASS recorded for the exact tree, and
there was none (the verdict file was keyed, correctly, by the attested 31dec912). That check exists only for pushes
that touch apps/, packages/ or root config, and only in a restricted process. Any other push would have gone to
main on the false claim.

The verdict FILE was right. What was wrong was agentq's chain: `Invoke-LandPregate` called `Set-GreenTree` and
journalled `land-pregate-ok` on the exit code alone. It never compared the tree it credited with the tree the gate
judged.

Two more paths had the same defect:

- **The exit-64 retry ran after the slot was put back.** It judged the lander's own branch, and its PASS was credited
  to the merge tree the land pushes.
- **The in-lock gate credited its PASS without looking at the attest either.** The land slot is agentq's own, so
  only a defect could make the two differ, but nothing would have noticed one.

### The audit (journal since 2026-12-15; attested trees exist in it from 2026-12-21T00:13Z)

- Since 2026-12-21 the signature - a pre-gate credits tree X while its own cloud job attested Y - occurred at most
  10 times, today's included. None of those trees reached main: each land re-gated on a newer tree or failed.
- Every land since the outage restart pushed exactly a tree a passing cloud gate:land attested.
- Most other lands pushed a tree no cloud run attested, by design: codai's own-tree reuse (`cloud-land-gate.ps1`,
  2026-11-27) passes a gate without a cloud run when the land's own files have a fresh verdict on an older base.
  The coordinator ruled on that separately (see "Reuse" below).

## Decision

### 1. Two pieces of evidence, and either one failing voids the verdict

A pre-gate's outcome - PASS or FAIL - is about tree X only when BOTH hold:

- **The cloud evidence names X.** For every `[agentq-cloud] queued <id>` line the gate's own log carries
  (agentq-cloud.ps1), the FIRST `[devcloud] attest sha S delta D tree T` line after it (runner-agent.mjs prints it
  right after the checkout, before the command's output) must have T == X. A job with no attest line binds nothing
  and fails the check. The log is the one run-build wrote for this gate command (`=== <gate>` header) since the gate
  started.
- **The slot never moved.** The gated slot's HEAD (`Get-SlotHeadMark`: commit, tree, and the byte length of the
  worktree's HEAD reflog) must be on X's commit when the gate starts and unchanged when it ends. A checkout that
  comes back to the same commit still grows the reflog, so it is caught too.

A gate that ran no cloud job (a local gate, or codai's reuse) is judged on the slot alone.

When the evidence fails:

- the pre-gate journals `land-pregate-untrusted` {tree, exit, attested, jobs, moved, why};
- nothing is written to the green ledger and nothing is quarantined - a red result on another tree is not the
  topic's;
- the land goes to the queue, where the land slot (which only agentq writes) gates the tree that is pushed.

The in-lock gate checks the cloud evidence only (`-NoSlot`). If its run attested another tree, the land is not
pushed: `land-gate-untrusted`, exit 6, nothing quarantined.

### 2. The gate is told which tree it judges

`Invoke-GateRun -ExpectTree X` hands the gate command `AGENTQ_GATE_TREE=X`, for the pre-gate and for the in-lock
gate. A wrapper can then refuse to judge any other HEAD before it spends a cloud run. codai's
`cloud-land-gate.ps1` does so with exit 65, which both engines classify as infra (`Get-GateFailureKind`): no
quarantine, and the land re-gates in the queue.

### 3. The slot is never moved under its lander

The restore puts the slot back only when it is still on the pre-gate commit. If someone moved it while the gate ran,
it stays where they put it (`land-pregate-slot-moved`); the caller's branch was never touched. The exit-64 retry now
runs inside the same `try`, before the restore, so it judges the land's tree.

### 4. Records written before the check are not trusted

- Every new credit records how it was verified: `verified` = `attest`, `slot-intact` or `land-slot`, on the green
  entry and on `land-pregate-ok` (with `attested` and `jobs`).
- `Test-GreenTree` ignores a `pre-gate` entry without `verified`, and `Get-PregateTree` (the in-queue narrowing)
  ignores a `land-pregate-ok` line without it.
- After the install, a tree the old engine pre-gated is gated once more. That also retires the false 23f233c2
  entry without editing any state.

### 5. A land never pushes past the repo's hooks

EB3's wave-2 land helper leaked `HUSKY=0` into `agentq land`; husky 9 exits 0 before any hook
(`[ "${HUSKY-}" = "0" ] && exit 0`). `Invoke-Land` now removes these from its own environment and journals
`land-env-scrubbed` {vars}, and the land prints the removal:

- `HUSKY=0` and `HUSKY_SKIP_HOOKS`;
- `SKIP_HOOKS`;
- `LEFTHOOK=0`;
- a `core.hooksPath` injected through `GIT_CONFIG_PARAMETERS` or `GIT_CONFIG_COUNT/KEY_n/VALUE_n`.

The caller's shell keeps its own environment.

### 6. The coordinator's path rule: an exact tree unless the land is docs only

Own-tree reuse may credit a push ONLY when the land touches nothing but `docs/**`, `plan/**` and ROOT-level `*.md`
(README, CHANGELOG, AGENTS.md). Any land touching apps/, packages/, scripts/, deploy/ (the codai1-pool router is
prod code), infra/, terraform/, .github/ or root config needs an exact-tree verdict - in the repo's hook and wrapper
AND in agentq, identically in every slot and engine, never depending on whether node_modules can be read.
A .md below the root can be bundled or read by a gate (prompts, instructions, doc-line-refs), so it counts as code.
EB1's fx-one-source (2026-12-25) showed why the rule must not be a toolchain probe: its pre-gate slots had no
node_modules, the wrapper's probe saw "no restriction", reused an own-tree verdict for an apps/ + packages/ land,
and agentq credited a tree no cloud run had seen; only the land slot's push refused it.

- agentq: config `landExactTree` ({ "<repo>": [globs] }, shipped `{"codai": ["docs/**", "plan/**", "*.md"]}`;
  `**` crosses directories, `*` does not). For a listed repo, a gate PASS that ran NO cloud job is credited only when
  every path the land changes matches a glob (`Get-LandExactPaths`); otherwise `land-pregate-untrusted` /
  `land-gate-untrusted` "an exact-tree verdict is required", nothing quarantined, the in-lock land not pushed.
- codai (separate commit, lands first): `cloud-land-gate.ps1` reuses only for such a land, and `.husky/pre-push`
  keeps the `AGENTQ_LAND_GREEN_TREE` skip only for such a push or when a cloud PASS is recorded for the exact tree.

Sequencing: the codai change lands BEFORE this agentq engine is installed. The other way round, a scripts/- or
deploy/-only land would get a reuse PASS from the old wrapper in the land slot that the new engine refuses to credit.

### 7. Gate closures work however agentq is invoked

A `.GetNewClosure()` block is bound to a dynamic module linked to the GLOBAL scope. agentq's functions live in
agentq.ps1's script scope, which that module sees only when agentq runs as its own process (`pwsh -File`). Called as
`& agentq.ps1` inside a session or a helper function, the land's admission gate could not resolve
`Test-LandSlotAdmitGate` and the land died the moment it was admitted (2026-12-25 16:29Z, 577ce447: exit 1 after
4 min in the queue, nothing pushed); the wedge-reap hook failed silently on every poll. Each closure now captures the
function itself (`$fn = ${function:Test-LandSlotAdmitGate}; { & $fn $repo }.GetNewClosure()`), which stays bound
to agentq's scope, `$script:` included. Verified in all three invocation modes.

Rejected:

- **Trust the exit code (the status quo).** It is the defect.
- **Correlate cloud jobs through the journal** (`cloud-queued`/`cloud-done` by session and time) instead of the
  gate's own log. The audit showed why not: one session often runs two lands at once, and the journal cannot say
  which job belonged to which gate. The log names the jobs of THIS run.
- **Never pre-gate in the caller's own slot.** That would close the trigger, at the cost of a slot per land. It
  stays an option; with the evidence check, a lander who works in its slot during its own pre-gate costs itself
  one re-gate and puts nothing at risk.

## Consequences

- A pre-gate whose slot the lander disturbs costs one in-queue gate instead of putting a false credit on main.
- After the install, each tree the old engine pre-gated is gated once more.
- New journal events: `land-pregate-untrusted`, `land-pregate-slot-moved`, `land-gate-untrusted`,
  `land-env-scrubbed`.
- New optional fields: `verified`, `attested` and `jobs` on `land-pregate-ok` and the green entry.
- No record format changes, and older engines ignore the new fields.
- Hot swap: a land that the old engine started keeps the old behaviour; the check applies to gates run by the new
  engine.
- Gate wrappers receive `AGENTQ_GATE_TREE`. A wrapper that ignores it is unaffected.

## Tests

New suite `land gate attest` (fake-gate.ps1 writes the log a cloud gate leaves when `FAKE_GATE_ATTEST=1`):

| Case | What it pins |
|---|---|
| G1 | The incident: the lander moves its slot mid-pre-gate. Not credited, the queue re-gates, the slot is left where the lander put it. |
| G2 | The cloud run attests another tree, with nothing moved. Not credited. |
| G3 | Control: an honest attest is credited, with `verified=attest`. |
| G4 | An in-lock attest mismatch is not pushed (exit 6) and nothing is quarantined; a re-land lands. |
| G5 | An old-engine pre-gate green entry is not trusted. |
| G6 | `AGENTQ_GATE_TREE` reaches both gates. |
| G8 | A red gate in a moved slot is not the topic's: no quarantine, the land lands. |
| G9 | landExactTree: a code land whose gates ran no cloud job is not pushed (exit 6), nothing quarantined. |
| G10 | landExactTree: a docs/ + root `*.md` land with no cloud job is credited (`slot-intact`) and lands. |
| G11 | landExactTree: a nested `pkg/README.md` counts as code - not pushed without an exact-tree attest. |
| H1 | `HUSKY=0` is removed and the push runs the hook without it. |
| Q1 | A real queued land run through `& agentq.ps1` inside a session is admitted and lands. |
| S1 | The exit-64 retry sits before the restore. |
| S2 | AST guard: no `GetNewClosure()` block calls an agentq function by name. |

Red first: the suite fails 29 of its 42 checks on the installed engine 30eded03 (the 13 that pass are the fixture and control checks: G1/G2 fixtures and lands, G2 restore, G3 lands/credited/skipped, G4 no quarantine and re-land, G5/G10/G11-control lands, H1 lands); Q1 reproduces the live crash there (exit 1, "not recognized"). Green: 42/42.
