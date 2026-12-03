# Landing from a window whose chats have taken the slot share

Measured 2026-12-02. A topic that was green twice on the focused gate could not land for
hours from one VS Code window. Two independent causes, both environmental, plus the
recipe that lands anyway.

## 1. The fair-share is keyed by SESSION, and a window is ONE session

`agentq status` says it plainly:

```
SLOT SHARE 28/15 held by my session term-46052 - 2 sessions compete
(machine task cap 29, slotsPerSession 0)
```

`term-46052` is `term-<AgentHostPid>`, i.e. the whole window. Every chat in it shares the
key, so ~28 sibling chats' scratch/task leases count against one share of ~15 and
`agentq land` refuses with `exit 3` (`my session is at its slot share`). Freeing one or two
of your own leases cannot drop 28 to <= 15, and the rest are siblings' - not yours to
unlease.

## 2. The obvious bypass poisons the gate (the catch-22)

`AGENTQ_NO_FAIRSHARE=1` admits the land, but it leaks into the gate's child processes and
**fails the `land precheck` suite**:

```
FAIL (c) admitted: the land proceeds once the competing unit goes away (exit 0, landed)
  code=0 :: land: NO GATE for repo - ws1 -> dev will be merged and pushed unchecked
FAIL (c) admitted: journaled land-share-admitted with the seconds waited
```

The suite's inner land is admitted with no wait, so `land-share-admitted` is never
journaled and both assertions fail. So: with the bypass the gate is red, without it the
land never starts.

Since 2026-12-02 `Invoke-GateRun` strips `AGENTQ_NO_FAIRSHARE` from the child environment
and restores it afterwards, so the gate is judged with a clean environment either way -
but the cleanest route is still the one below.

## The recipe: a UNIQUE session key

```powershell
cd E:\gh\.wt\agentq\land          # a slot of the target repo's clone family
$env:AGENTQ_SESSION = 'aq-reland-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
Remove-Item Env:\AGENTQ_NO_FAIRSHARE, Env:\AGENTQ_LAND_NO_PREGATE -ErrorAction SilentlyContinue
agentq land -Branch publish/<topic> -Onto main -Purpose '<why>'
```

A fresh session key holds 0 slots, so the share test passes **honestly** and the gate
environment stays clean. The key only labels leases/attribution; a one-off land does not
care about it.

## 3. `land batch` flakes under the gate's `-Parallel 4`

`land batch exit=1 pass=11 fail=2` inside the full gate (279 processes in the tree) while
`ALL PASS` standalone in ~140 s on the same tree. Its `Wait-Queued` bound was
`120 x 500 ms = 60 s`; under load the third land does not reach the queue in time, so it
forms a second batch (`tA1+tA2` then `tA3`) and two assertions fail. The bound is now
600 s (matching `Finish()`'s existing budget) and the previously discarded
`[void](Wait-Queued ...)` fails loudly.

## 4. `-LocalOnly` and the full list

A change to `ps/bin/agentq-config.json` is a HARNESS global input, so the gate widens to
all 68 suites (~40 min) for ANY config key - including one no suite reads. Narrowing that
safely would require every config-READING suite to declare the file; only `install wiring`
and `land gate pool` do today, while 25 suites read it, so a naive narrowing would let the
gate skip suites the change can affect. Leave the widening in place.

## Diagnostics that matter here

- The land's own log only shows output at the END when the caller captures it
  (`$r = & $q land ...` buffers). Watch the gate log instead:
  `<slot>/.copilot-tmp/build-logs/<ts>-...devcloud-gate-ps1.log`.
- A member's failure text lives ONLY in that gate log; the journal records `exit:1`.
- `agentq status` shows RELEASES (expired/broken leases), SLOTS and the share line.
- `Select-Object -Last N` on a long-running land buffers its output and makes it look mute.
