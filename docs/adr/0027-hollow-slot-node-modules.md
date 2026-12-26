# ADR 0027: a hollow pnpm slot gets a donor's node_modules, and slot prep never runs in the cloud

Status: proposed to the coordinator 56d6cfca on 2026-12-26 (GO request "(2) hollow slots"; on silence, built red-first
as batch 5). Builds on ADR 0003 W1-4 (slot readiness, `Prepare-Slot`) and on codai's F2 hook deferrals (2026-12-25:
a pre-commit step that cannot RUN in an agent process defers to the land gate instead of failing).

## Context

On 2026-12-26, 12 of the 28 codai task/scratch slots had no `node_modules`, and an agent leasing one could not commit:

- **Prep ran in the cloud.** codai's `scripts/slot-prep.ps1` runs `agentq run -Resource install -- pnpm install` with no
  `-Where`, so `cloudDefaultWhere: cloud` sent it to ws-codai. That day: 91 slot-prep installs and 46 kodwen-sdk dist
  builds, every one in the cloud, every one rc 0 in about 3 s. None of them can make a LOCAL `node_modules`.
- **The record lied.** Every prep record said `ready: true`, including the 12 hollow slots. Nothing flagged a hollow
  slot until its first commit.
- **An agent process cannot run pnpm at all.**
  - The Copilot app's agent processes run under Windows RedirectionGuard. They may not traverse a junction or symlink
    created by a non-admin user (os error 448, ERROR_UNTRUSTED_MOUNT_POINT). This is a host mitigation and is never
    bypassed.
  - codai pins `pnpm@12.9.1` and the global pnpm is 12.3.4. pnpm's self-switch reads through its own links, so
    `pnpm --version` already fails with 448 inside codai.
  - A local install from an agent process failed the same way (WS10, 10:43Z), and so did vmui's slot prep (06:11Z).
  - The warm slots were built by unrestricted contexts, e.g. scratch-6 by terminal session term-70088.
- **Why warm slots commit and hollow ones do not.** codai's `precommit-format-staged.mjs` probes `node_modules/prettier`.
  - In a warm slot it is a link: lstat works and stat fails with 448. The probe reads `env-blocked`, the hook exits 3,
    and formatting is deferred to the land gate.
  - In a hollow slot lstat fails with ENOENT. The probe reads `missing` and the hook falls back to
    `pnpm exec prettier`. pnpm cannot start, the hook exits 1, and the commit is blocked.

## Decision

1. **A hollow pnpm slot is cloned from a donor** (`Copy-SlotNodeModules`, before the repo's prep script runs).
   - **Donor:** the main clone or a sibling slot whose `pnpm-lock.yaml` is byte-identical to the slot's. Its CURRENT
     lockfile (`node_modules/.pnpm/lock.yaml`) must list every importer the slot's lockfile lists, so a filtered or
     partial install is never cloned. The freshest install wins.
   - **Done by the leasing process itself, never reading THROUGH a link:**
     - every real file is hard-linked (same volume; copied if NTFS refuses, e.g. at its 1024-link limit);
     - every link is recreated with the donor's own target (an absolute target inside the donor is re-rooted);
     - pnpm's state files at the node_modules root and every `.bin` shim are copied with the donor's absolute path
       rewritten to the slot's;
     - the same is done for each importer's `node_modules`.
   - **All or nothing.**
     - A marker `.agentq-clone-incomplete` is written first and pnpm's `.modules.yaml` last.
     - A clone that fails, times out (`slotPrepCloneMaxMin`, default 15) or sees its donor change is deleted with a
       link-safe delete that removes link entries and never touches their targets.
     - An interrupted clone is recognised by its marker and redone at the next prep.
     - A `node_modules` the clone did not start is never touched.
   - The hard links are made by `slotPrepCloneThreads` workers (default 8). Measured on a real codai donor (scratch-6:
     134k files, 17.9k directories, 5.1k links): 479 s on one thread, 53 s on eight. Identical result: link targets
     equal the donor's, package files are hard links, state files and shims name the new root, and the hook probe reads
     `env-blocked`.
   - Journal: `slot-prep-cloned` (donor, lockfile, counts, seconds).
2. **Slot prep is pinned to this machine.**
   - The repo's prep script runs with `AGENTQ_WHERE=local`, so every `agentq run` it starts stays here.
   - The generic pnpm path runs `agentq run -Where local`.
   - A slot-prep install or build in the cloud returns 0 and leaves the LOCAL slot exactly as it was, while taking a
     place in a devcloud member's queue.
3. **Readiness is truthful.** A pnpm slot with no `node_modules/.modules.yaml` after prep is never ready, whatever the
   prep script returned. The record names why (e.g. `no node_modules donor: ...`), and the journal records
   `slot-prep-failed`.

## Rejected

- **Install from an unrestricted helper (a scheduled task) at slot prep.**
  - It runs agent-requested work outside the host's RedirectionGuard. That is the same class as the job-object breakaway
    rejected in ADR 0026's Proposal B.
  - The slot is agent-writable: a link planted in it could redirect an unrestricted writer, which is exactly the attack
    the mitigation blocks.
  - It also buys an agent nothing. A link is untraversable for it whoever created it; even the clone's own fresh link
    reads `env-blocked`.
- **Junctions to the donor's package directories instead of hard links.** That would be seconds instead of a minute,
  but the slot would break whenever the donor is reinstalled or pruned.

## Consequences

- A hollow codai slot can commit from an agent process: the hook defers exactly as it does in a warm slot.
- In an agent process codai's prep script now fails truthfully on its local-only steps (the kodwen-sdk dist build,
  `pnpm exec husky`) where it used to "pass" in the cloud. The prep record then says so. Routed to codai: skip those
  steps when pnpm is env-blocked.
- codai's hook should also defer when prettier is `missing` AND pnpm itself is env-blocked, which covers a slot with no
  donor (routed; not agentq's).
- Windows only. Elsewhere the clone reports itself unavailable and the truthful-readiness rule still applies.
