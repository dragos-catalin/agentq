import { describe, expect, it } from "vitest";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// OQ-085 (2026-12-11): a Windows suspend kills scheduled-task processes. GCE suspend hibernates the guest;
// on resume the memory returns but the devcloud-agent task's process tree is gone and, with no trigger, the
// workspace comes back RUNNING with a frozen heartbeat and never claims a job (measured on ws-vitals-win-2).
// The fix is the Windows Task Scheduler idiom for this: an extra trigger that fires when the task is NOT
// running, plus -MultipleInstances IgnoreNew so a second agent is never started while one is alive. This
// pins the registration so the triggers cannot silently disappear again (the failure it prevents is a
// silent no-heartbeat Windows workspace, not a loud error).
const here = path.dirname(fileURLToPath(import.meta.url));
const ps1 = fs.readFileSync(path.resolve(here, "..", "cloud", "workspace-startup.ps1"), "utf8").replace(/\r\n/g, "\n");

describe("devcloud-agent scheduled task registration", () => {
    it("registers the task at all (a blind extractor must not pass)", () => {
        expect(ps1).toMatch(/Register-ScheduledTask\s+-TaskName\s+\$task\b/);
    });

    it("has an AtStartup trigger (covers a boot independently of the one-shot Start-ScheduledTask)", () => {
        expect(ps1).toContain("New-ScheduledTaskTrigger -AtStartup");
    });

    it("has a repeating trigger so a RESUME relaunches the agent (the process dies on suspend)", () => {
        expect(ps1).toMatch(
            /New-ScheduledTaskTrigger -Once -At '00:00' -RepetitionInterval \(New-TimeSpan -Minutes \d+\)/,
        );
    });

    it("wires the triggers into Register-ScheduledTask", () => {
        expect(ps1).toMatch(/Register-ScheduledTask[^\n]*-Trigger \$tStartup, \$tDaily/);
    });

    it("keeps -MultipleInstances IgnoreNew so the repetition never starts a second agent", () => {
        expect(ps1).toMatch(/New-ScheduledTaskSettingsSet[^\n]*-MultipleInstances IgnoreNew/);
    });

    // The main task's own repetition cannot recover a FROZEN instance (its state stays Running, so IgnoreNew
    // refuses to relaunch it). The watchdog is a separate short task that stops a stuck instance and starts a
    // clean one; it must not depend on the main task's state, so it checks for a node process itself.
    it("writes a watchdog that restarts the agent when node is gone", () => {
        expect(ps1).toContain("$D\\agent-ensure.ps1");
        expect(ps1).toMatch(/Where-Object \{ \$_.CommandLine -match 'runner-agent\\\.mjs' \}/);
        expect(ps1).toMatch(/Stop-ScheduledTask\s+-TaskName \$task/);
        expect(ps1).toMatch(/Start-ScheduledTask\s+-TaskName \$task\b/);
    });

    it("registers the watchdog as its own task that can run in parallel with a frozen tick", () => {
        expect(ps1).toMatch(/Register-ScheduledTask -TaskName \$ensureTask[^\n]*-Trigger \$eDaily/);
        expect(ps1).toMatch(/New-ScheduledTaskSettingsSet[^\n]*-MultipleInstances Parallel/);
    });
});
