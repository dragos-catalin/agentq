# ADR 0024: an environment block is never silent - deferrals are journalled with the sha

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

What was missing is the record. A deferral printed in a hook's output is gone when the terminal is. The one-off HUSKY=0
commits were documented by hand, with an `agentq note` per commit.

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

## Alternatives considered

- **Filter the deferral lines by timestamp.** Rejected: hook and agentq clocks are the same machine's, but a commit
  that the hook refused and that is retried within the same second, or a skewed `at`, would mis-attribute. The byte
  offset is exact.
- **Let the hook call agentq itself.** Rejected: the hook does not know the sha (the commit does not exist yet), and
  the repo must not depend on agentq being installed (CI and the cloud pool run the same hooks).
- **Keep HUSKY=0 with a note.** Rejected by the coordinator: it skips the steps that could run.

## Consequences

- A deferral is visible per sha in the journal (`agentq journal`, the store). The coordinator's "was this formatted?"
  becomes a query instead of a hunt through hook output.
- The deferral file grows by one short line per deferred step. It lives in the slot's git dir, and a slot's git dir
  is reset only when the slot is recreated. At a few lines per commit that is acceptable; rotation can come later
  without changing the contract (a shrunk file is read whole).
- Nothing changes for a commit whose hook defers nothing: no file read beyond one `stat`, and no event.

## Tests

- `commit hook deferred` (ps/tests/test-commit-hook-deferred.ps1), driving `agentq commit` against a real repo whose
  pre-commit hook writes deferral lines on demand:
  - D1: one deferral -> one event with the committed sha and tree, the step and the file, and the printed line;
  - D2: none -> no event;
  - D3: lines already in the file before the commit are not attributed to it;
  - D4: a refused commit journals nothing, and the next commit does not inherit its line;
  - D5: two steps -> one event naming both, in order.
- Red first: on the engine before this change, D1 (event, printed line) and D5 fail - 3 checks.
