# 2026-12-03 — a cloud job whose bundle the workspace cannot apply is now retried with a full one

Status: **fixed, landed, and verified live on ws-frontiers.** Files: `ps/bin/agentq-cloud.ps1`,
`ps/tests/test-agentq-cloud-heal.ps1`.

## The failure

Every cloud run from a `frontier-kit` tree died in ~4 s:

    [agentq-cloud] bundle 47b9f775b..7d6fddb99 (0,0 MB, base known)
    error: Repository lacks these prerequisite commits: 47b9f775bfd9a8e02aaaf00e8ed305f2735d3850
    [devcloud] ERROR: bundle fetch failed (prerequisite missing? the client re-sends a full bundle on retry)
    [devcloud] exit 1

The client picks its bundle base from `ws/<ws>/repos/<repo>.json`, which is a **cache of what the workspace's
disk holds, never data** (`cloud/runner-agent.mjs` says so in its own comment). A workspace that was recreated,
rebaked or reset keeps a checkout with FEWER commits than the claim still names, so the thin bundle cannot
apply. Two things already existed and neither helped the client that was actually holding the bad base:

- `healKnownClaims()` (AL-244) prunes the claim, but it runs **in the runner at startup** — it cannot help a
  client that already read the claim;
- the runner's own message and the land gate's message both promised "the client re-sends a full bundle on
  retry", and **nothing implemented the retry**.

Measured age of the offending claim when this was fixed: `at: 2026-11-26T08:06:06Z` — six days. The bucket
carries `frontier-kit.json.bak-20261126` and `.bak-20261126T0759`, i.e. it had been backed up by hand and never
repaired.

## The fix

- `-FullBundle` — ignore the claim and ship the whole history. This is the manual remedy, now an API.
- `Test-StaleBundleBase` (pure) — true only for a non-zero exit, a THIN bundle, a log carrying the runner's own
  words, and not already forced full. The last input is what **bounds** the retry: the retry passes
  `-FullBundle`, and a full run never re-enters.
- `Repair-StaleBundleClaim` — best effort; re-reads then drops exactly the one sha this run proved
  unapplicable. It only ever REMOVES, and a shorter claim can only make the next client ship a bigger bundle,
  so it can never turn a working job into a failing one.
- On that failure the client re-invokes itself with the ORIGINAL argv plus `-FullBundle` and exits with the
  child's code. The failed attempt keeps its own journal row and its own repo evidence row: it really ran.

## Evidence (live, ws-frontiers, 2026-12-03)

Run 1, from a clean `--shared` clone of `origin/main`:

    [agentq-cloud] bundle 47b9f775b..7d6fddb99 (0,0 MB, base known)
    error: Repository lacks these prerequisite commits: 47b9f775bfd9a8e02aaaf00e8ed305f2735d3850
    [agentq-cloud] 20261203-125118-e31eeb exit=1 total 4,0s
    [agentq-cloud] the workspace advertised 47b9f775b but could not apply the thin bundle - re-submitting ONCE with a full bundle
    [agentq-cloud] claim dropped 47b9f775b: True
    [agentq-cloud] -FullBundle: ignoring the workspace's advertised shas, sending the whole history
    [agentq-cloud] bundle full 7d6fddb99 (0,3 MB, base none)
    [agentq-cloud] queued 20261203-125124-574ec9 on ws-frontiers ...: bash scripts/cloud-gate.sh
    [devcloud] run on ws-frontiers (16 vCPU): bash scripts/cloud-gate.sh
    All checks passed!            <- ruff
    414 passed, 17 skipped, 1 deselected in 25.18s
    [devcloud] exit 0
    [agentq-cloud] 20261203-125124-574ec9 exit=0 total 31,7s

Run 2, same tree, immediately after:

    [agentq-cloud] workspace already has 7d6fddb99, no bundle
    [devcloud] exit 0       414 passed, 17 skipped, 1 deselected in 24.97s

i.e. no second wasted attempt: the state is healthy for the next caller.

**One correction worth keeping.** The claim was still advertising `47b9f775b` afterwards, and that is now
CORRECT, not a failed repair: the full bundle delivered that commit to the workspace, so the runner's own
`publishKnown` proves it with `cat-file` and keeps it. The client's drop was the right call at the moment it
was made (the sha was unprovable then), and the two writers converge in the safe direction. A future reader
must not "fix" that line by deleting it.

## Tests

`ps/tests/test-agentq-cloud-heal.ps1` — `ALL PASS`, 65 checks. The seven `(retry)` checks DRIVE the pure
detector (positives and negatives, including "a FULL bundle that failed is NOT retried" and "an unrelated
failure is left alone"), and the wiring is pinned so the recovery cannot be left orphaned. The gate ran this
suite (`cloud heal` is not in the narrowed skip set) and the file's own gate was `BUILD OK 503s`.

Cost of the two acceptance runs: **0 EUR marginal** (fleet workspace already up).
