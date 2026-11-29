# agentq-proposals

Triage the trust-surface proposal queue (default `~/.copilot/rules/proposals`), so a proposal can be
**disposed** instead of only filed. It exists because an agent can write a `*.proposal.json` but cannot
retire one, so the queue only grows and a later proposal that corrects an earlier one becomes invisible
(applying a superseded proposal is a regression).

```powershell
$t = "$env:USERPROFILE\.copilot\bin\agentq-proposals.ps1"   # installed
# or, from the checkout:  E:\gh\agentq\ps\bin\agentq-proposals.ps1

pwsh -NoProfile -File $t list                       # every proposal + its disposition
pwsh -NoProfile -File $t list -Json                 # machine-readable
pwsh -NoProfile -File $t stale -Days 7              # only proposals older than 7 days (0 = all)
pwsh -NoProfile -File $t dupes                      # same normalised rule+reason, oldest first
pwsh -NoProfile -File $t disposition -Id <ulid> -State applied -By agent:me -Note 'shipped in ...'
pwsh -NoProfile -File $t verify                     # self-check; PASS/FAIL
```

## Verbs

| Verb                                                             | Does                                                                                                                                                                                      |
| ---------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `list` (default)                                                 | Table: id, age(days), rule, one-line reason, author, disposition. `-Json` for the array.                                                                                                  |
| `stale [-Days N]`                                                | Same as `list` filtered to `age >= N` days (default 7; `-Days 0` = everything).                                                                                                           |
| `dupes`                                                          | Groups with more than one member under one NORMALISED key (rule + reason lower-cased, whitespace collapsed, punctuation stripped), oldest first - so a human sees which supersedes which. |
| `disposition -Id <ulid> -State <s> -By <id> [-Note x] [-Update]` | Writes the SIDECAR `proposals/<ulid>.disposition.json` (`{id,state,by,note,at}`). Idempotent: a rewrite keeps the first `at` unless `-Update`.                                            |
| `verify`                                                         | Queue readable, every sidecar parses and carries `id/state/by/at`, and no proposal file was modified by this tool. Prints `PASS`/`FAIL`.                                                  |

States: `always-superseded` | `superseded-by` | `applied` | `not-needed`.

## Guarantees

- **A proposal file is never opened for writing, renamed or deleted** - it is the owner's record. Only a
  sidecar is written, next to it. `list`/`stale`/`dupes`/`verify` are strictly read-only.
- A disposition is idempotent; re-running with the same or a new state replaces the sidecar but keeps the
  original `at` unless `-Update` is passed.
- Exit codes: `0` ok, `1` `verify` found a problem, `2` usage / missing target. `disposition` on a
  missing proposal exits `2` and writes nothing.

## Queue location

`-Queue <dir>`, else `$env:AGENTQ_PROPOSALS_DIR`, else `$HOME\.copilot\rules\proposals`.

## Tests

`pwsh -NoProfile -File ps\tests\test-agentq-proposals.ps1` - 33 checks on an isolated temp queue
(empty queue, one proposal, duplicates, `stale -Days 0`, a parseable sidecar, idempotent re-disposition
and `-Update`, a missing target exiting 2, `verify` PASS and FAIL).
