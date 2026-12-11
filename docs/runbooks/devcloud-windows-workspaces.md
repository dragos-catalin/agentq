# devcloud Windows workspaces — the agent supervisor, and the two ways it dies

A devcloud **Windows** workspace (VM `ws-<name>`, image `devcloud-ci-win-*`, provisioned by
`E:\gh\vmui\infra\devcloud\workspace.ps1 -Os windows`) runs the runner through

```
windows-startup-script-ps1  ->  workspace-startup.ps1  ->  scheduled task `devcloud-agent`
                                                              ->  C:\devcloud\agent-loop.ps1
                                                                    ->  node C:\devcloud\runner-agent.mjs
```

The task runs as the local admin user `dev`, with `-ExecutionTimeLimit 0`, `-MultipleInstances IgnoreNew`.
`agent-loop.ps1` is the Windows `systemd Restart=always`: it re-runs node after it exits, appending to
`C:\devcloud\agent.log` (rotated at 20 MB).

## The delivery contract for `runner-agent.mjs`

The runner is delivered through **GCE instance metadata**, one file per key, from the checkout at provision
time: `runner-agent`, `spec-marker`, `windows-startup-script-ps1`. `runner-agent.mjs` **statically imports
`./spec-marker.mjs`**, so the sibling must be shipped too — a static import that is not delivered makes node
exit at LOAD (`ERR_MODULE_NOT_FOUND`) before `main()`, with no heartbeat, no `agent-log-tail` and no claim.
`test/runner-agent-delivery.test.ts` pins every static sibling import to be delivered by both startups.

## Failure 1 — the sibling module was not shipped (OQ-084, 2026-12-11)

The import was added 2026-12-03 but neither startup shipped `spec-marker.mjs`. Any workspace whose metadata
`runner-agent` carried the import (a fresh provision) came up with a **crash-loop**: node exited every 3 s
with `Error [ERR_MODULE_NOT_FOUND]: Cannot find module 'C:\devcloud\spec-marker.mjs'`, the VM looked idle and
`devcloud-cost-watch` suspended it. Fixed by shipping `spec-marker` (both startups + the provisioner).

## Failure 2 — a suspend kills the scheduled-task processes (OQ-085, 2026-12-11)

GCE _suspend_ sends ACPI S3 and the guest hibernates; _resume_ restores the memory but Windows **terminates
processes that were started by a scheduled task**. The `devcloud-agent` task had been started once by the
startup script (which runs at **BOOT only, not on resume**), so a resumed workspace came back RUNNING with a
**frozen heartbeat** and no path back (measured `ws-vitals-win-2`: suspended 10:42Z, resumed 10:46Z, heartbeat
stuck for 6+ min; same as the owner's `ws-vitals-win`).

HARDENING (helps only when the wrapper is actually GONE): register the task with an **AtStartup trigger** and
a **once-a-minute repetition** (`-MultipleInstances IgnoreNew`), plus a separate short **watchdog** task
(`devcloud-agent-ensure`, every minute, `-MultipleInstances Parallel`) that stops a stuck instance and starts a
fresh one when no `node ... runner-agent.mjs` is running. `test/workspace-startup-task.test.ts` pins both.

**MEASURED LIMIT (2026-12-11, ws-vitals-win-2)**: neither the task's own repetition **nor** the watchdog
brought the heartbeat back after a resume - 12 × 15 s and 14 × 15 s polls stayed frozen at the pre-suspend
heartbeat, and the startup script had completed (`DEVCLOUD_STARTUP_OK` in the serial output). The guest's
process/task state is unusable after the resume, so **no in-guest relaunch is a reliable fix**.

RELIABLE FIX (control plane): `devcloud-cost-watch` (codai `apps/jobs`, every 15 min) now calls
`deadAgentVerdict` - a RUNNING managed **runner** whose `ws/<ws>/heartbeat` EXISTS but is older than
`DEAD_AGENT_MIN` (5 min) is RESET, not just suspended, so a clean guest boots and re-runs the startup script.
An interactive devbox / mac is never auto-reset and a workspace that never heartbeated is not judged. The
action appears in the daily report e-mail, which is the runtime signal that a workspace had a dead agent.
`agentq-cloud.ps1 -Status` prints `agent: STALE ...` for the same condition, and its on-submission HEAL
already resets a workspace that never claims the job.

## Diagnosing a Windows workspace without ssh/IAP

The guest has no reachable ssh channel (direct and `--tunnel-through-iap` both time out; no `windows-keys`),
but four channels reach the outside:

```powershell
# 1. startup-script output (boot): ::devcloud-agent started / DEVCLOUD_STARTUP_OK / ::devcloud-startup failed
gcloud compute instances get-serial-port-output ws-<name> --zone europe-west4-a --project codai-training
# 2. the tail of C:\devcloud\agent.log, uploaded by the agent at every main() start on Windows
gcloud storage cat gs://dragos-devcloud-devcloud-jobs/ws/<name>/agent-log-tail
# 3. the heartbeat (state + idleSec), written every 30 s
gcloud storage cat gs://dragos-devcloud-devcloud-jobs/ws/<name>/heartbeat
# 4. which agent a boot would write (a version that carries the spec-marker import is current)
gcloud compute instances describe ws-<name> --zone europe-west4-a --project codai-training --format='get(metadata.items.runner-agent)'
```

## Refreshing a workspace after a fix in this repo

A change to `cloud/runner-agent.mjs` / `cloud/spec-marker.mjs` / `cloud/workspace-startup.ps1` reaches an
existing VM only on its **next boot** (the boot script rewrites the files from metadata). Do it surgically:

```powershell
# normalise to LF, then push the files as metadata and REBOOT
$md = Join-Path $env:TEMP 'devcloud-md'; New-Item -ItemType Directory -Force $md | Out-Null
foreach ($f in 'runner-agent.mjs','spec-marker.mjs','workspace-startup.ps1') {
  [IO.File]::WriteAllText((Join-Path $md $f), ([IO.File]::ReadAllText("E:\gh\agentq\cloud\$f") -replace "`r`n","`n"), [Text.UTF8Encoding]::new($false))
}
gcloud compute instances add-metadata ws-<name> --zone europe-west4-a --project codai-training `
  --metadata-from-file "runner-agent=$md\runner-agent.mjs,spec-marker=$md\spec-marker.mjs,windows-startup-script-ps1=$md\workspace-startup.ps1"
gcloud compute instances reset ws-<name> --zone europe-west4-a --project codai-training   # boot -> applies it
```

`-UpdateAgent` on Windows only rewrites metadata and relies on the **idle agent adopting** it within ~60 s —
useless when the agent is already dead, so a `reset` (boot) is the reliable path. A workspace whose agent is
down also looks idle to `devcloud-cost-watch`, which suspends it; the heartbeat is the evidence to reset it.
