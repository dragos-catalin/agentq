# devcloud job contract - v2

One command, run on a warm workspace against an exact git state, with a result that names that state.
Client: `ps/bin/agentq-cloud.ps1` (and `agentq run -Where cloud`). Runner: `cloud/runner-agent.mjs` on the
workspace VM. Transport: one GCS bucket in the control project (`dragos-devcloud-devcloud-jobs`), or a
directory for a local / BYO / test executor (see [Transports](#transports)). Objects under `jobs/` expire
after 7 days (bucket lifecycle).

## Objects

| object                      | writer | when                     | content                                                                                                                                                                                                                                                                             |
| --------------------------- | ------ | ------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `jobs/<id>/bundle`          | client | before the spec          | `git bundle` of `HEAD` minus the newest known sha that is an ancestor of HEAD (full HEAD bundle when none); it must carry the spec's `sha`                                                                                                                                          |
| `jobs/<id>/patch`           | client | before the spec          | `git diff --cached --binary <sha>` of the working tree, untracked included, built in a temp index                                                                                                                                                                                   |
| `ws/<ws>/queue/<id>.json`   | client | **last**                 | the spec (below); its arrival makes the job claimable                                                                                                                                                                                                                               |
| `jobs/<id>/claimed`         | runner | on claim                 | `{at, host}`                                                                                                                                                                                                                                                                        |
| `jobs/<id>/alive`           | runner | on claim, every ~10 s    | `{at, host, pid, intervalSec}` while an ACCEPTED job runs (never for a refused spec), rewritten every `intervalSec` (default 10); deleted once `result.json` is published - see [Liveness](#liveness)                                                                               |
| `jobs/<id>/log`             | runner | every ~2 s               | the whole log so far (rewritten, not appended)                                                                                                                                                                                                                                      |
| `jobs/<id>/result.json`     | runner | **last**, create-only    | see [Result](#result); written once, never overwritten                                                                                                                                                                                                                              |
| `jobs/<id>/cancel`          | client | any time                 | any non-empty body: a queued job is retired unrun, a running one is killed (exit 125)                                                                                                                                                                                               |
| `ws/<ws>/heartbeat`         | runner | every 30 s               | `{at, host, state: idle\|busy\|suspending, idleSec}`                                                                                                                                                                                                                                |
| `ws/<ws>/busy`              | runner | start + end of every job | `{job, host, at, timeoutSec, until}` — present ONLY while a job runs. A client that is about to reset a wedged workspace reads it first, so it never reboots a VM out from under a peer's run. `until` = `at + timeoutSec`: a marker past its deadline is a wedge, not a live peer. |
| `ws/<ws>/repos/<repo>.json` | runner | after each sync          | `{repo, shas[≤30], at, host}` — commits this workspace has                                                                                                                                                                                                                          |

## Spec

```json
{
  "v": 2,
  "id": "20261012-020511-a1b2c3",
  "repo": "codai",
  "sha": "<HEAD sha, read ONCE by the client>",
  "bundle": true,
  "patch": true,
  "cmd": "pnpm --filter @codai/common typecheck",
  "timeoutSec": 3600,
  "lane": "gate",
  "purpose": "why",
  "session": "term-123",
  "noInstall": false,
  "submittedAt": "2026-10-12T02:05:11Z",
  "client": "HOST",
  "deltaDigest": "<sha256 hex of the exact patch bytes uploaded>",
  "expectTree": "<git tree id of sha + patch>"
}
```

- `id` = `yyyyMMdd-HHmmss-<6 hex>`; queue order is lexical, i.e. FIFO by submit time.
- `repo` = name of the common git dir's parent, lowercased (same key as agentq resources).
- `sha`, the bundle and the patch describe ONE state: the client reads `HEAD` once, builds the patch against
  that sha (never a live `HEAD`), and checks that the bundle carries it (its `HEAD` is the sha or a
  descendant; a `HEAD` moved sideways mid-submit submits nothing).
- `deltaDigest` (v2, optional) = lowercase sha256 of the exact bytes uploaded as `jobs/<id>/patch`; with no
  patch, the sha256 of empty input (`e3b0c442...b855`).
- `expectTree` (v2, optional) = the git tree id the checkout must have after checkout + apply: the client's
  `write-tree` of the same temp index the patch was diffed from, or `<sha>^{tree}` when no patch travels.
- `abandonedAt` is OPTIONAL, and written by the CLIENT rather than the runner. When a client gives up
  before any runner claimed the job (no `result.json` within `timeoutSec + 15 min`) it REWRITES the queue
  entry with this field instead of deleting it. A runner that reads a spec carrying it retires the entry
  through the ordinary delete-on-claim path and runs NOTHING, so an abandoned job can never be picked up
  later by another VM on a stale sha while the client's ledger already says "no result". A spec without
  the marker is a real job; marking rather than deleting is deliberate, because the delete is
  irreversible and this is a shared bucket.
- `cmd` runs under `bash -lc` in the checkout with `CI=1`, `FORCE_COLOR=0`, and
  `TURBO_API/TURBO_TEAM/TURBO_TOKEN` for the devcloud turbo remote cache.

## Claim

GCS: the runner lists `ws/<ws>/queue/`, reads the first object and deletes it with
`ifGenerationMatch=<generation>`. Only the runner whose delete returns 204 owns the job, so several
runners can share one queue. FS: see [Transports](#transports) - same guarantee, exactly one winner.

## Runner steps

1. Refuse a spec whose `v` this runner does not run (today `1` and `2`; a missing `v` or a body that is not
   JSON included): publish a result with exit `64` and `reason` (`unsupported spec version` /
   `unreadable spec`), touch nothing, run nothing. An accepted spec starts its `jobs/<id>/alive`
   ([Liveness](#liveness)).
2. `git init` the checkout once (`/work/<repo>`); `git fetch <bundle> HEAD:refs/devcloud/in/<id>`.
3. `git checkout -f --detach <sha>`; `git clean -ffdx` keeping `node_modules .turbo target .gradle .pnpm-store`
   plus metadata `devcloud-clean-keep`.
4. Fetch the patch and compute its sha256. v2 with `deltaDigest`: a different digest is REFUSED here (exit
   `65`) - the patch is never applied. Then stage it on a throwaway view (step 5) and remove every file the
   patch ADDS that is already on the disk: the clean keeps the warm-cache paths, so a previous job's copy of
   a delta-added file (e.g. under `target/`) survives there, and `git apply` would refuse the whole delta
   ("already exists in working directory"). Only those exact files go - never the rest of the cache, never a
   path reached through a symbolic link. Then `git apply --binary <patch>`.
5. Attest the tree (every version): a throwaway index seeded from the checkout's own (stat cache; mtime
   kept for git's racy-entry check), `read-tree --reset <sha>`, `apply --cached <patch>`, then - after the
   real apply - `add -u` and `write-tree`, with a throwaway object directory that borrows the checkout's as
   an alternate - the checkout's index and objects are never written. The warm caches never enter it (they
   are untracked and `add -u` adds no untracked path), even in a repo that does not gitignore them; a file
   the patch ADDS is in it even under a kept path. `ls-files --others -x <the clean's keep list>` names what
   the clean should have removed and did not. v2 with `expectTree`: a different tree, a tree that could not
   be computed, or any such leftover is REFUSED (exit `65`, `mismatch` details) - the command never runs.
6. Publish the known shas list.
7. `pnpm install --frozen-lockfile --prefer-offline` only when the sha256 of `pnpm-lock.yaml`
   differs from the last install in that checkout (skipped with `noInstall`).
8. Run `cmd` with the timeout (process group killed, exit 124).
9. Flush the log, publish `result.json`, delete `jobs/<id>/alive`. The log's last line is the runner's own
   `[devcloud] exit <n>`. Every log upload runs on one chain (an older upload can never land after a newer
   one), and the final one is retried (4 attempts, 1.1/2.2/4.4 s apart - the bucket allows one write per
   second per object) before `result.json` is published.

A v1 spec runs exactly as before: v2 fields on it are ignored (the attestation is still reported).

Cancel: the runner polls `jobs/<id>/cancel` every 5 s while a job runs. A step that is running is killed
with its process tree; a cancel that lands BETWEEN two steps (nothing to kill) stops the next step from
starting. Either way the job ends with exit `125` - whatever code the killed process returned (`1` after
SIGKILL or `taskkill /F`) - `cancelled: true` and a published result. A refusal or a timeout that raced the
cancel is reported as the cancel too (its `reason` is kept).

## Result

```json
{
  "v": 1,
  "id": "20261012-020511-a1b2c3",
  "exit": 0,
  "durSec": 48.1,
  "phases": { "sync": 0.4, "install": 0, "run": 47.2 },
  "host": "ws-codai",
  "vcpu": 32,
  "finishedAt": "2026-10-12T02:06:01Z",
  "specV": 2,
  "sha": "<the commit checked out (git rev-parse HEAD), null if never checked out>",
  "deltaDigest": "<sha256 of the patch bytes applied; of empty input when none; null if never fetched>",
  "tree": "<attested tree, null if not computed>"
}
```

- `specV`, `sha`, `deltaDigest`, `tree` are written for EVERY spec version: they say which exact work the
  result belongs to. All four are additive, so the result document keeps `v: 1`.
- A refusal adds `reason` (`unsupported spec version`, `unreadable spec`, `delta digest mismatch`,
  `tree mismatch`, `tree unverifiable`) and, for 65, `mismatch` (`{deltaDigest|tree: {expected, actual}}`,
  `untracked: {count, sample}`). `cancelled: true` marks a client cancel (exit 125).
- `logComplete: false` (2026-12-25): the final log upload never landed, so the log does not carry the
  `[devcloud] exit` trailer and the exit code is not backed by its evidence. Absent when the log landed.
  The client never counts an exit 0 whose log lacks the trailer as a pass, with or without this field: it
  re-reads the log (3 x 2 s) and then exits `66` (evidence incomplete, re-run).
- Published **create-only**: GCS `ifGenerationMatch=0` (412 = it already exists), FS `open(..., 'wx')`
  (EEXIST). A second writer - a duplicate run, a runner back late from a partition - never replaces a
  published result; it only logs that it found one.

The client accepts a result only when `result.id` is the job id and, when present, `result.sha` and
`result.deltaDigest` are the ones it submitted. Anything else is journalled as `cloud-stale-result` and the
run FAILS with `65` (its exit belongs to other work). A result with no `sha` (a runner older than v2, or one
that stopped before the checkout) is accepted on its id and journalled with `attribution: unattributed`.

## Liveness

`jobs/<id>/alive` = `{at, host, pid, intervalSec}` is the per-JOB signal that a runner is still working on
it. Written when the runner accepts the claimed spec, rewritten every `intervalSec` seconds (FS:
`DEVCLOUD_ALIVE_SEC`; GCS: optional metadata `devcloud-alive-sec`; default 10) whether or not the job
prints anything, and deleted (best effort) once `result.json` is published. A refused spec (exit `64`) never
writes it; a failed write is logged, never fatal. Nothing else answers the question: the log is flushed
only on output, `nodes/<host>.json` is not refreshed during a job, and `busy` is one shared last-writer-wins
key (in FS mode every runner on the root shares it).

- A client MAY treat a claimed job (no `result.json`) whose `alive.at` is older than 3 x `intervalSec` as
  lost, and resubmit the work under a NEW id. The old id's late result, if one ever comes, stays create-only
  under the old id and is never accepted for the new one (the client checks `result.id`). `at` is the
  runner's clock: on GCS the object's own `updated` time is the skew-free alternative.
- A runner that cannot publish its result stops refreshing and leaves its last `alive` behind: it goes
  stale, the same signal as a dead runner.
- A runner older than this object never writes it: a claimed job with no `alive` at all says nothing about
  liveness, and the client falls back to its own timeout.

## Transports

`DEVCLOUD_TRANSPORT` selects the runner's storage; unset = `gcs`, what every workspace VM runs.

- `gcs`: the bucket and keys above, configuration from GCE instance metadata.
- `fs` (`DEVCLOUD_FS_ROOT=<dir>`): the same objects as files under one directory, for an executor without
  GCP. Workspace-scoped keys drop `ws/<ws>/`: `queue/<id>.json`, `claimed/<id>.json`, `jobs/<id>/...`,
  `heartbeat`, `busy`, `nodes/<host>.json`, `repos/<repo>.json`. No metadata, no secret, no suspend
  (idle never suspends; there is no VM). Optional: `DEVCLOUD_WS`, `DEVCLOUD_HOST`, `DEVCLOUD_WORK`,
  `DEVCLOUD_JOBS_DIR` (default `<root>/work`), `DEVCLOUD_TMP`, `DEVCLOUD_CLEAN_KEEP`, `DEVCLOUD_ALIVE_SEC`.
  - A client writes every object, the spec LAST, under a dot-name and renames it in (dot-names are never
    listed): a reader never sees half a file.
  - Claim = an EXCLUSIVE create (`'wx'`) of `claimed/<id>.json` with the entry's bytes, then the queue entry
    is removed. Not a rename: on Windows a rename is not exclusive (measured 2026-12-19, node 26 / NTFS: 8 of
    8 processes renaming the same queue file at once all "succeeded"; `'wx'` gave exactly one winner every
    round). The entry's sha256 at list time is its `generation`: a claim fails when the entry changed since
    (the bucket's `ifGenerationMatch`), so a spec rewritten in between is re-read on the next pass.
  - `result.json` is create-only (`'wx'`); every other write is temp file + rename (last writer wins).
- Importing `runner-agent.mjs` starts nothing; `node runner-agent.mjs` starts the loop, `--once` runs one
  pass and exits. `runOnce(fsTransport(root), opts)` is the same pass for tests and self-scheduling
  executors (`test/runner-agent-fs.test.ts`). The loop keeps the VM's supervisor contract on every transport
  (it exits after a > 5 min freeze or a stalled loop), so a long-lived FS executor runs under a supervisor
  too (systemd, a scheduled task, a wrapper loop).

## Idle and suspend

After `devcloud-idle-min` minutes (metadata, default 15) without a job the runner calls
`instances.suspend` on itself. The VM service account has the custom role `devcloudSelfSuspend`
(`compute.instances.get`, `compute.instances.suspend`) bound **on the instance only**. A jump in wall
time on the next loop tick means the VM was resumed: the idle clock restarts.

The client resumes a `SUSPENDED` VM (or starts a `TERMINATED` one) before uploading, so the
resume overlaps the delta upload.

## Exit codes (client)

Remote exit code; `3` = could not submit, or no result before `timeoutSec + 15 min`; `2` = usage;
`4` = nothing submitted (workspace unavailable, or `HEAD` moved under the submit). From the runner, `64` =
it could not execute the work (e.g. an unsupported spec version) and `65` = it refused a checkout that was
not the submitted sha/delta/tree; `65` is also the client's own exit for a stale result. `agentq run` runs
the work locally on `4`, `64` and `65` (unless `cloudStrict`), and the land gate classifies `64`/`65` as
infra, never as a verdict on the topic.

## Journal

The client appends to `~/.codai/coord/journal.jsonl`: `cloud-queued` (with `sha`, `specV`, `deltaDigest`,
`expectTree`), then `cloud-done` (exit 0) or `cloud-fail`, with `resource=cloud:<ws>`, `kind=cloud`, `lane`,
`waitSec` (submit → claimed, resume included), `holdSec` (remote duration), `resumeSec` when the VM was
resumed, `phases`, `attribution` (`verified` / `unattributed` / `stale`) and `tree`. A rejected result also
writes `cloud-stale-result` (expected vs found id/sha/deltaDigest, the runner's `reason`).
`agentq metrics` reads these next to local runs.

## Versioning

- A runner runs only the spec versions it knows (`1`, `2`) and refuses any other - a missing `v` included -
  with exit `64` and a result: an unknown version may carry a field whose meaning it does not know.
- Additive OPTIONAL fields whose absence changes nothing keep the version. A field a runner must ENFORCE
  (v2: `deltaDigest`, `expectTree`) bumps it, so a runner that knows the version can be held to it. A runner
  older than v2 never read `v`: it runs a v2 spec as v1 and its result carries no `sha` - which is exactly
  what the client reports as unattributed.
- `result.json` evolves additively and keeps `v: 1`.
