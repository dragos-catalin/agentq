# ADR 0025: an install never changes an existing live config key silently - it refuses unless the key is accepted

Status: accepted (coordinator ba444d3f, 2026-12-25: "(g) config-union guard: GO, provided it only refuses or flags an
install whose config merge would drop or change an existing key. No loosening."). Amends the config merge described in
`ps/install.ps1` (2026-10-19 onwards); builds on ADR 0009 stage 0 (the installer is the one way to change the live
tree).

## Context

`ps/install.ps1` never replaces the live `bin\agentq-config.json`; it MERGES the checkout's config into it. The merge
was built incident by incident, and three of its rules CHANGE keys the live copy already has:

- **an array grows** - the live list keeps its items and order and gains the checkout's (2026-11-23: a new gate suite
  never reached `gateSuites.agentq` while arrays were "installed wins");
- **`landGate` is checkout-owned** - a land gate is repo policy, so a changed gate replaces the live one (2026-11-25);
- **a shape change propagates** - a live scalar the checkout turned into a list takes the list (2026-12-11).

Each rule fixed a real silent drop. Together they mean an install can silently rewrite a value somebody set on purpose.
The live config is where the fleet's deliberate, temporary mitigations live:

- At the P1 install on 2026-12-25 the operator emptied `landHookToolchainPaths.codai` (B5: the paths whose lands a
  restricted process must not push without an exact-tree verdict) to `[]`.
- The next install's array union would have put `apps/**` and `packages/**` straight back, with nothing but an
  `added landHookToolchainPaths.codai += ...` line in the install output.

Nothing in the merge can tell a stale live value from a deliberate one. Only the person installing can.

## Decision

1. **The guard compares, it does not merge.** Before any file is copied and before the test gate runs, `install.ps1`
   computes the merged config exactly as the copy step will, and diffs it against the live config key by key (nested
   maps recursively; any other value by its compact JSON). Every EXISTING live key the merge would drop or whose value
   it would change is a finding, named by its dotted path (`landHookToolchainPaths.codai`, `gateSuites.agentq`,
   `landGate.vmui`). The diff is generic on purpose: it judges the merge's result, not its rules, so a future merge
   rule cannot slip past it.
2. **An unaccepted finding refuses the install.** Exit 4, each finding printed with its live and merged value, and
   nothing written or gated. The fix is explicit and per key: `-AcceptConfigChange <path>[,<path>]`, exact dotted
   paths as printed. A parent path does not accept its children, and an accept that matches no finding is reported
   and has no effect.
3. **Accepted changes are printed and recorded.** Each accepted change prints a `config: ACCEPTED` line, and the
   manifest (`bin\agentq-install.json`, field `configAccepted`) records `path: live -> merged`, so `agentq doctor`'s
   manifest and the `.backup\<ts>` copy of the previous config together say what changed and who allowed it.
4. **`-Check` flags the same findings** (a `CONFIG:` line per key, before the `DRIFT:` line); it still writes nothing.
5. **Nothing is loosened.** New keys are still added freely, local scalar values are still kept, and the merge writes
   exactly what it wrote before. The guard can only stop an install, never change one.

## Consequences

- An install that grows a list in the checkout (a new gate suite in `gateSuites.agentq`, a new burst target) now
  needs `-AcceptConfigChange gateSuites.agentq`. That is the price, and it is deliberate: the same mechanism that
  delivers a new suite is the one that would undo a mitigation.
- `agentq-install-sync.ps1 -Apply` (install.ps1 -SkipTests from a clean checkout) inherits the refusal: when a
  checkout change would alter an existing key, the auto-sync logs `install FAILED exit=4` with the reason and leaves
  live as it was, until a person installs with the accept.
- The batch-3 install (fix/agentq-post-install-3) is the first one through the guard: `landHookToolchainPaths.codai`
  is accepted ((g) = RESTORE, coordinator ba444d3f), together with `gateSuites.agentq` (the batch's three new suites: land release slot, commit hook deferred, hookc infra). Those two are exactly what `-Check` lists against the live install.
- Tests (`install` suite, 3g): an unaccepted array growth is refused with exit 4 and the live config byte-identical;
  -Check flags it; accepting another path does not cover it; the exact path installs and is recorded in the manifest;
  the pure diff names a grown list and a dropped key and nothing else; a new key alone (case 3) is never refused. The existing merge cases (3c/3d/3e/3f) pass their accept explicitly, and their
  merge assertions are unchanged.
