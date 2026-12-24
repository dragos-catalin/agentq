# ADR 0018: worktrees the Copilot app manages are outside worktree.ps1's lifecycle; the prune task's destructive steps are gated

Status: accepted (coordinator a51e87c8 for the owner, P0 2026-12-24). Amends ADR 0001 (`migrate` backs up and removes
EVERY non-standard worktree; `prune` removes any clean, pushed, idle one). Supersedes nothing.

All times below are 2026-12-24 UTC.

## Context

- The hourly scheduled task `copilot-worktree-prune` runs `worktree-prune-task.ps1`, which runs `agentq sweep`,
  `worktree.ps1 prune -All`, `worktree.ps1 migrate -All -OlderThanHours 24`, `jobs.ps1 prune -Days 7` and the store sync.
- 19:58Z (`~/.codai/worktree-prune.log`, run 21:58:31+02:00): "removed
  ...\CopilotCodingHome\<id>\copilot-worktrees\codai\test-user-special-chainsaw clean, pushed, idle", and branch
  `test-user-kodwen-kv-fabric-design` deleted. That was session eba03164 (WS10), active all day. Earlier runs removed
  test-user-vigilant-enigma (WS3, 01f3a992, active), jubilant-telegram, psychic-waddle, didactic-potato,
  cautious-eureka, bookish-lamp and bookish-pancake.
- The session's working directory disappeared mid-task, and its shell, git and search then failed with "Working
  directory does not exist".
- A Copilot app session's checkout is a registered linked worktree of the `E:\gh` clone. Right now
  `git -C E:\gh\codai worktree list` shows four, at
  `C:/Users/vladu/AppData/Local/Microsoft/Copilot/User Data/CopilotCodingHome/<id>/copilot-worktrees/codai/test-user-*`.
- A session that works through leased slots (AGENTS.md) never edits its own checkout. So for a LIVE session every
  disposability test in `Get-Assessment` passed:
  - the checkout is clean (no tracked or untracked changes);
  - it is pushed (its HEAD is on origin);
  - its idle clock (reflog, `HEAD` mtime) never moves;
  - `Test-InUseByProcess` searches process COMMAND LINES, and a shell's working directory is not on its command line.
- The same worktrees would have gone through two more doors:
  - `migrate` treats every non-standard worktree idle for 24 h or more as legacy and backs it up, then removes it;
  - `relocate` moves a dirty non-root worktree into `E:\gh\.wt`.
- Mitigation by the coordinator (20:33Z):
  - the task is disabled, which also paused sweep, jobs prune and the store sync;
  - empty directories were recreated for four of the sessions.

## Decision

1. **An app-managed worktree is never removed, moved, migrated or parked by `worktree.ps1`.**
   - A worktree is app-managed when its path has a `\copilot-worktrees\` segment or lies under `\CopilotCodingHome\`
     (any case).
   - The app creates these worktrees and removes them when it archives the session.
   - The rule is the path alone:
     - **No liveness probe.** Liveness evidence (a process that names the path, the checkout's own activity) is
       exactly what failed here. Asked to "keep it when liveness can't be determined", the answer is to keep every
       app worktree: nothing short of the app removing it proves its session is archived. The coordinator's simplest
       safe rule is to never touch `copilot-worktrees\*`.
     - **`copilot-meta.json` is not a signal.** `worktree.ps1 new` writes it into OUR worktrees' admin directories
       (codai/task-1 carries one), and real app worktrees do not have it.
   - Where the rule applies:
     - `Get-Assessment` checks it first, right after the main-tree check, so it also precedes "missing on disk";
     - `prune` keeps the worktree before the park decision;
     - `migrate` and `relocate` skip it;
     - `remove` refuses it, and `-Force` does not override the refusal;
     - `Remove-WorktreeSafe` refuses it whichever caller asks: it is the last line of defence.
2. **`git worktree prune` never drops an app worktree's registration.** `worktree.ps1` runs it through
   `Invoke-GitWorktreePrune`, which skips it in two cases:
   - while any app-managed worktree of the clone has no `.git` on disk;
   - under `-WhatIf`. Before this change, `prune -WhatIf` still ran `git worktree prune`; a dry run now changes nothing.
3. **The task runs its destructive steps only when `worktreePruneTask` is true (default false).**
   - With `worktreePruneTask: true`, `worktree-prune-task.ps1` runs `prune -All` and `migrate -All -OlderThanHours 24`.
   - When it is false, absent, or the config is unreadable, both run with `-WhatIf`, after a logged "DRY RUN only -
     <why>" line.
   - `agentq sweep`, `jobs prune` and the store sync run either way.
   - Each step runs in its own `pwsh`. A throw in one step no longer ends the task, and the `What if:` lines reach
     the log.
   - This is the requested split. The task can be enabled again at once: housekeeping resumes, and the dry-run log
     proves the fix on the live machine. The prune itself comes back later with one config edit.

## Consequences

- Leftover checkouts are never cleaned by agentq. If the app archives a session but fails to remove its checkout,
  the checkout stays. That costs disk, not work. `worktree.ps1 list` shows it as app-managed, and a human removes it
  with git.
- While an app worktree is registered but missing on disk, `git worktree prune` is skipped for that clone.
  - A removed legacy worktree's registration then stays until a later run, with one `note` line per repo and run.
  - Nothing is lost.
- Residual: `Initialize-Slot` (agentq-v2.ps1) still runs `git worktree prune` when it rebuilds an unregistered slot.
  - That is rare: the first lease of a slot, or a broken slot.
  - It can only drop the registration of an app worktree whose directory is ALREADY gone. No file is lost, and
    `git gc` does the same after three months.
  - The lease hot path is left untouched. Revisit this if a registered app worktree is ever seen missing.
- Hot-swap: `worktree.ps1` and the task script are read fresh by every invocation, and no state format changes.
  - `install` adds `worktreePruneTask: false` to the installed config as a new key.
  - Installed values win on install, so a later `true` survives reinstalls.
- Rollout:
  1. Install.
  2. Enable `copilot-worktree-prune` again. Housekeeping resumes, and the log shows "DRY RUN only" with every app
     worktree kept as app-managed.
  3. After one or more clean dry-run logs, set `worktreePruneTask: true` in the INSTALLED config, with an
     `agentq note`.

## Tests

Suite `worktree app guard` (`ps/tests/test-worktree-app-guard.ps1`, in `gateSuites.agentq`).

- Before this change, 14 of its 22 checks were red: A1-A4, B1, C1, D1, E1, F1, F2, G1, G3, G4 and G6.
- The controls pass before and after:
  - A5: a legacy worktree that is clean, pushed and idle is still removed.
  - A6: our own slot that carries `copilot-meta.json` is still judged as a slot.
  - B2: `migrate` still backs up and removes a legacy worktree.
  - E0/E2: a real prune still drops a stale legacy registration.
  - G2/G5: housekeeping runs either way, and `worktreePruneTask: true` turns the destructive steps on.
- The coordinator's three cases are all "kept", because the rule ignores liveness:
  - an alive session is kept (A1-A3 cover this a fortiori);
  - a worktree with no session is kept: A1 is the incident's exact shape (clean, pushed, idle, no process);
  - unknown liveness is kept.
