# 0015 - Archive agent work before reaping it

Status: **accepted** (2026-12-05).

## Context

Agents put non-deliverable work in scratch places that are swept on a timer: `E:\gh\.scratch` (3 days),
`.copilot-tmp` in leased slots (14 days), drive roots and `C:\temp` (24 h), `_orphans` / `_bundles`.
Agents are routinely interrupted (context limit, crash, session closed) and a later agent cannot resume
work that the sweeper already deleted. One such case was a complete program plan that existed only in a
scratch directory, days from deletion. The sweeper also judged age by the top-level LastWriteTime, so a
directory with fresh files deep inside could look old.

## Decision

1. `ps/bin/work-archive.ps1` keeps a local, content-deduplicated bare git repo
   (`E:\gh\.archive\agent-work.git`, override `AGENTQ_WORK_ARCHIVE`). Each save is one commit under
   `refs/archive/<date>/<label>-<time>-<rand>` with `ARCHIVE-META.txt` and `ARCHIVE-SKIPPED.tsv`.
   Regenerable trees (node_modules, .git, build outputs, venvs, caches), binary extensions and files over
   100 MB are listed, not stored. Nested repos are recorded (`ARCHIVE-GIT/*.txt`, status) and their
   unpushed commits saved as bundles. `index.jsonl` beside the repo has one line per save. gc never prunes.
2. `stray-reaper.ps1` archives every agent-work entry before deleting it, and **fails closed**: if the
   archive library cannot load or a save fails, the entry is kept and logged. Age is the newest write
   anywhere inside the entry. A `KEEP` / `.keep` file at the entry's top level pins it forever.
3. Recovery: `work-archive.ps1 list [-Filter x]`, `show -Ref r`, `restore -Ref r -To <empty dir>`.

## Consequences

- Deleting scratch no longer loses text work; only listed large/binary files can still be lost.
- The archive grows (dedup keeps near-duplicate exports cheap) and is local only: it can contain `.env`
  files and must never be pushed anywhere.
- The nightly reaper run is slower on days it archives large entries.
- Covered by `test-work-archive.ps1` and section (8) of `test-stray-reaper.ps1`, with mutation checks
  (dropping the fail-closed return, or the KEEP rule, fails the suite).
