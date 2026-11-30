# Ledger - run the Codwen ledger from agentq

The Codwen **Ledger** is one append-only, git-native record log for the state
agentq agents must not lose: work trackers, handoffs and memory notes. One
command adds one JSON line and git merges two writers with the union driver, so
nobody edits a shared file in place and no update is torn. Full design and the
record schema: `E:\gh\standard\docs\ledger.md`.

agentq exposes the engine through a tiny wrapper, so any agent can use it from an
agentq checkout without a global install:

```
node tools/ledger.mjs <track|handoff|memory> <cmd> [...args]
```

Example - record one tracker item, then read it back:

```
node tools/ledger.mjs track init --ledger t
node tools/ledger.mjs track add --tracker t --id BC-0317 --title "Inbox direction"
node tools/ledger.mjs track list
```

The wrapper resolves the `codwen` CLI (this machine's checkout first, then a
global `@codwen/standard`) and forwards every argument verbatim, exiting with the
child's status - 2 for a bad call or an unknown kind, 1 if it could not spawn.
Commands: init add set note close reopen drop claim release list show view
check status.

Scope: this page documents the wrapper only. Wiring a `ledger` verb into the
agentq dispatcher (`ps/bin/agentq-v2.ps1`) is a separate change and is
deliberately NOT done here.
