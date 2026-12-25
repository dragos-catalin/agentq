# ADR 0024: an environment block is never silent - deferrals are journalled with the sha, land deps follow a stamp

Status: accepted (coordinator ba444d3f, 2026-12-25, follow-ups F2 and F3 after P1, approved as designed and
packaged). Builds on ADR 0023 (a gate verdict is credited only to the tree its evidence attests) and on codai
1a0ae0bccac4 (the repo side: environment blocks are exit 3, never a verdict).

## Context

Agent processes on the fleet's Windows host run with a restricted token. Windows RedirectionGuard (os error 448) - a
host security mitigation, which is never bypassed or disabled - refuses to traverse the pnpm store's links and the
WinGet `Links\` symlinks. So such a process cannot load prettier, start pnpm, or execute `gitleaks.exe`/`rg.exe`
through their WinGet links. The gates read every one of those as a FAILURE, and gitleaks' even as "a potential
secret". The practical result was HUSKY=0 as routine (EB3, WS10, d0ac8ca5 on 2026-12-25), which skips EVERY step,
including the ones that could run: the secret scan, the ASCII check, and the legacy-brand check.

codai 1a0ae0bccac4 (the follow-up topic; F1 + F2-codai + the WS10 design (7) a-f) changes the repo side:

- A step that cannot RUN exits 3 (environment), never 1, and only on the 448 signature.
- The pre-commit DEFERS a step only when the land gate re-runs the same check on the land's exact tree: prettier (F1
  puts a no-new-drift prettier ratchet into gate:land), the platform gates, and turbo lint/typecheck/test.
- Every other step still blocks, and a step that RAN and failed still blocks.

What was missing on the agentq side is twofold:

- **The record.** A deferral printed in a hook's output is gone when the terminal is. The one-off HUSKY=0 commits were
  documented by hand, with an `agentq note` per commit.
- **The land slot's own install.** `agentq land` runs `pnpm install` in the land slot when a topic changes the
  lockfile. A restricted process cannot start pnpm, so EB3's land exited 10 in 1 s on 2026-12-25. The one-off
  AGENTQ_NO_LAND_INSTALL=1 that let it through then left the land slot's node_modules behind main with nothing to
  notice.

## Decision

### 1. The hook writes the deferral; `agentq commit` journals it with the sha (F2-agentq)

- **The contract.** A repo hook that defers a step appends ONE JSON line per deferred step to
  `$(git rev-parse --git-path agentq-hook-deferrals.jsonl)`: `{at, step, reason, indexTree, files}`.
  - The file sits inside the git dir, so it never shows as a change. In a slot it is the slot's own worktree git dir.
  - `indexTree` is `git write-tree` at the moment of the deferral; `files` lists the staged paths (capped).
  - codai writes it with `scripts/hooks/record-hook-deferral.mjs`. Any repo may use the same contract.
- **The attribution is by byte offset, not by clock.** `agentq commit` notes the file's length just before
  `git commit` runs, in the same critical section, under `commit:<repo>`. After a successful commit it reads only the
  bytes past that length.
  - A line written by an earlier attempt that the hook then REFUSED is therefore never attributed to a later commit,
    and a refused commit journals nothing: there is no sha to attach it to.
  - A file that shrank meanwhile (rewritten) is read whole.
- **The record.** `commit-hook-deferred {sha, tree, steps, files, indexTrees, treeMatch, purpose, repo}`, plus one
  printed line: `agentq: commit <sha> - the pre-commit DEFERRED <steps> to the land gate`.
  - `treeMatch` says whether the hook saw the tree that was committed. It is false when a later hook step re-staged
    files, for example a regenerated artefact.
  - The record replaces the hand-written notes of the one-off HUSKY=0 commits.
- **What it is not.** The record is information, not a gate. The guarantee that a deferred check is judged comes from
  the land: the gate runs on the exact tree (ADR 0023), and gate:land runs every deferrable step. A commit that never
  lands needs no such guarantee.

### 2. The land slot installs on a stamp; an env-blocked install defers to a gate that installs (F3)

- **The lag.** `Restore-LandDeps` installed the merged lockfile in the land slot only when the TOPIC's diff touched a
  lockfile. So any install that did not happen - AGENTQ_NO_LAND_INSTALL=1 (EB3's one-off on 2026-12-25), a failed
  install, a hand edit - left the land slot's node_modules behind main until the next lockfile-changing land. Measured
  that day: apps/hub -> @codai/providers.
- **The stamp.** Every successful install writes `git rev-parse --git-path agentq-deps.json` in the land slot:
  `{lockfiles: {path: blob}, at, session, cmd}`. The install runs when:
  - the topic changed a lockfile (as before);
  - the stamp names other blobs than HEAD's lockfiles - the lag, whatever caused it;
  - or there is no stamp yet, but only for a repo that declares landInstallInGate. Any other repo keeps the old
    trigger until its first successful install writes a stamp. So the change never adds an install that a
    restricted process could fail on.
  - AGENTQ_NO_LAND_INSTALL=1 is still honoured. It is journalled (`land-install-skipped`) and leaves the stamp stale,
    so the next land resyncs.
- **Under os error 448.** pnpm's own bootstrap cannot start in a restricted process (EB3's land exited 10 in 1 s).
  - **Declared repo** (new config `landInstallInGate.<repo>`, a JSON true; codai is true because its cloud gate
    installs the exact lockfile in the workspace it gates). The failure carries the 448 signature, so:
    - the install is skipped, journalled `land-install-envblocked {exit, lockfiles, tail}`, with one loud line;
    - the stamp is NOT advanced;
    - the land goes on with `$script:LandDepsStale` set. From then on a gate PASS counts only from a cloud run that
      attested the exact tree (ADR 0023's `how = attest`). A green-ledger entry not verified that way no longer skips
      the gate (`land-gate-green-stale-deps`).
    - A gate that ran in this process judged stale deps, so pass or fail it proves nothing. Exit 10,
      `land-deps-stale-local-gate`, decided BEFORE the red/infra read, so no topic is quarantined for the
      environment.
    - A declared repo with no land gate also exits 10: nothing would install the exact lockfile.
  - **Undeclared repo, or any failure without the 448 signature:** exit 10, as before.
- **The resync.** The first land from an unrestricted process (the owner's terminal, any unrestricted agent) finds the
  stale stamp and installs. The coordinator's decision (F3.3): there is NO scheduled task. A task running as the owner
  would execute outside the app's RedirectionGuard on the agents' behalf. In restricted lands nothing local reads
  node_modules: every such step is 448-blocked and covered by the exact-tree verdict.

### 3. A tool agentq runs is resolved to a binary that RUNS here

- **The defect.** git-publish.ps1 and git-wip-snapshot.ps1 called bare `rg` for their SECRET discovery (the env and
  key files to encrypt before a publish or into a snapshot). On the fleet's host the first `rg` on PATH is the WinGet
  `Links\rg.exe` symlink, which a restricted process cannot execute. PowerShell does not even report the 448: it says
  "StandardOutputEncoding is only supported when standard output is redirected". Both tools died in every restricted
  process (suite `devbox tools`: 24/31 in the P1 full run, green only with a working rg forced first on PATH).
- **The rule.** `ps/bin/runnable-tool.ps1` `Resolve-RunnableTool <name> <WinGet package>`:
  - a candidate counts only when RUNNING it (`--version`) exits 0, never by its name or its error text;
  - candidates are every match on PATH in order, then the tool's WinGet PACKAGE exe - the file the link points to,
    which is a plain file and runs;
  - no candidate runs -> it THROWS ("installed, but no copy of it can run in this process"), and nothing installed
    -> "not installed". A secret scan must never read "could not run" as "nothing found".
- This is the agentq twin of codai's gitleaks resolver (codai 1a0ae0bccac4, scripts/hooks/resolve-gitleaks.mjs).
  Nothing traverses the untrusted link; the mitigation stays in force.

### 4. The doctor says "not judged here" instead of "broken" when it cannot read a package

- `empty-package-store` tested each `node_modules\.pnpm\<entry>\node_modules\<name>\package.json` with `File.Exists`.
  That swallows every error, so:
  - a package behind a link this process may not traverse (448) read "missing";
  - a store the process could not even list read as "no store", and was silently skipped.
- Every MISS is now read once more (`Directory.GetFiles`, which throws). A 448 makes the entry NOT JUDGED, and a store
  that cannot be listed is named too. Both go into one `warn` row with the count and the slots, plus a summary suffix,
  and are never counted as broken. A real miss (file not found) stays a FAIL. Only misses pay the second read.
- Measured on the live fleet the same day (54,943 entries in 41 slots): 32 findings were REAL broken entries, 1 entry
  and 1 whole store (gta-nexus/task-2) could not be read.
  - A real broken entry is a package directory without package.json: file not found, not 448. For example,
    codai/task-1 bcrypt@6.0.0 holds only a nested node_modules, while codai/task-2's copy is intact.
  - Correction for the record: after the P1 install these FAILs were reported as 448 false positives. That was wrong
    for all but one.

## Alternatives considered

- **Filter the deferral lines by timestamp.** Rejected: hook and agentq clocks are the same machine's, but a commit
  that the hook refused and that is retried within the same second, or a skewed `at`, would mis-attribute. The byte
  offset is exact.
- **Let the hook call agentq itself.** Rejected: the hook does not know the sha (the commit does not exist yet), and
  the repo must not depend on agentq being installed (CI and the cloud pool run the same hooks).
- **Keep HUSKY=0 with a note.** Rejected by the coordinator: it skips the steps that could run.
- **Install on no stamp for every repo.** Rejected: the first land of an undeclared repo would try an install the
  old code never tried, and a restricted process would fail it with exit 10 - a new failure, introduced by a
  hot-swapped install while 10+ sessions land.
- **Skip every env-blocked install.** Rejected: a repo whose gate runs locally would then gate on stale deps. Only a
  repo that declares its gate installs may skip, and only behind a cloud attest.
- **A scheduled owner task to resync the land slot.** Rejected by the coordinator (F3.3, above).

## Consequences

- A deferral is visible per sha in the journal (`agentq journal`, the store). The coordinator's "was this formatted?"
  becomes a query instead of a hunt through hook output.
- The deferral file grows by one short line per deferred step. It lives in the slot's git dir, and a slot's git dir
  is reset only when the slot is recreated. At a few lines per commit that is acceptable; rotation can come later
  without changing the contract (a shrunk file is read whole).
- Nothing changes for a commit whose hook defers nothing: no file read beyond one `stat`, and no event.
- The land slot's deps follow main's lockfile, not only lockfile-changing topics. The first unrestricted land after a
  lag pays one install (`--frozen-lockfile --prefer-offline`).
- In a declared repo, a restricted land never fails on its own install any more, and can never push on a local verdict
  about stale deps. Before the first unrestricted install writes a stamp, every restricted codai land attempts the
  install once (about 1 s to the 448) and journals `land-install-envblocked`. That is the visible signal that the
  land slot lags.

## Tests

- `commit hook deferred` (ps/tests/test-commit-hook-deferred.ps1), driving `agentq commit` against a real repo whose
  pre-commit hook writes deferral lines on demand:
  - D1: one deferral -> one event with the committed sha and tree, the step and the file, and the printed line;
  - D2: none -> no event;
  - D3: lines already in the file before the commit are not attributed to it;
  - D4: a refused commit journals nothing, and the next commit does not inherit its line;
  - D5: two steps -> one event naming both, in order.
- Red first: on the engine before this change, D1 (event, printed line) and D5 fail - 3 checks.
- `land install` (ps/tests/test-land-install.ps1), real lands with a fake `pnpm` on PATH that can fail plainly or
  with pnpm's 448 bootstrap error, and the fake gate's cloud-attest mode:
  - 4: the opt-out leaves the stamp stale;
  - 5: a stale stamp installs although the topic changed no lockfile, and the stamp then names main's lockfile;
  - 6: a fresh stamp means no install;
  - 7: 448 + declared + a cloud-attested gate -> lands, journalled, stamp not advanced;
  - 8: 448 + declared + a local gate -> exit 10, nothing pushed, nothing quarantined;
  - 9: 448 + undeclared -> exit 10;
  - 10: a non-448 failure in a declared repo -> exit 10.
- Red first: on the engine before this change, 10 of the F3 checks fail; cases 1-4 of the suite (CS-56) still pass.
- `devbox tools` (ps/tests/test-devbox-tools.ps1): git-publish and git-wip-snapshot run in a restricted process whose
  PATH has the 448-blocked WinGet link first. 24/31 before this change (all 7 failures at the rg call), 34/34 after
  (the 31, plus 3 resolver checks: skip a copy that cannot run; nothing runs -> throws; not installed -> throws).
- `agentq doctor` case 3b: an intact package behind a real junction, next to a really broken entry. In a restricted
  process the junction is untraversable, so the 448 is real, not simulated. The intact package is never broken, the
  hollow one still fails, and one warning counts the unread entry. In an unrestricted process the junction is read
  and there is no warning. 3 checks red before this change (in this host's restricted process); 108/108 after.
