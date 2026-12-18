import { describe, expect, it } from "vitest";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// The devcloud workspaces receive the runner through GCE instance METADATA, one file per key
// (provisioner: vmui `infra/devcloud/workspace.ps1` -> keys `runner-agent`, `spec-marker`). On 2026-12-03
// runner-agent.mjs grew a STATIC sibling import (`import { isAbandonedSpec } from "./spec-marker.mjs"`)
// and nothing shipped the sibling: on any VM whose metadata carried the import, node exited at LOAD with
// ERR_MODULE_NOT_FOUND before main() - no heartbeat, no agent-log-tail, no job ever claimed, so the
// workspace looked idle to devcloud-cost-watch and was suspended. That is exactly OQ-084 (2026-12-11):
// ws-vitals-win-2 booted with the import and never wrote ws/vitals-win-2/heartbeat.
//
// This pins the whole delivery chain so the class cannot come back: EVERY static sibling import of the
// runner must (a) exist beside it in the checkout, (b) be fetched from its metadata key by the Linux
// startup, and (c) be written by the Windows startup.
const here = path.dirname(fileURLToPath(import.meta.url));
const cloud = path.resolve(here, "..", "cloud");
const read = (p: string): string => fs.readFileSync(p, "utf8").replace(/\r\n/g, "\n");

const runner = read(path.join(cloud, "runner-agent.mjs"));
// Group 1 of this pattern is always present, but noUncheckedIndexedAccess types it `string | undefined`
// and the loop below (key, path.join, existsSync) cannot take an undefined - it broke `pnpm typecheck`
// on CI (TS18048/TS2769/TS2345, 2026-12-18). The filter is a type predicate, not a silent drop.
const siblings = [...runner.matchAll(/from\s+"\.\/([\w.-]+\.mjs)"/g)]
    .map((m) => m[1])
    .filter((n): n is string => Boolean(n));

describe("devcloud runner delivery is complete", () => {
    it("found the runner's static sibling imports (a blind extractor must not pass)", () => {
        expect(siblings.length).toBeGreaterThan(0);
    });

    for (const name of siblings) {
        const key = name.replace(/\.mjs$/, "");
        describe(name, () => {
            it("exists beside the runner in the checkout", () => {
                expect(fs.existsSync(path.join(cloud, name))).toBe(true);
            });

            it("is fetched from metadata by the Linux startup", () => {
                const sh = read(path.join(cloud, "workspace-startup.sh"));
                expect(sh).toMatch(new RegExp(`^md ${key}\\b`, "m"));
                expect(sh).toContain(`/opt/devcloud/${name}`);
            });

            it("is written by the Windows startup", () => {
                const ps1 = read(path.join(cloud, "workspace-startup.ps1"));
                expect(ps1).toContain(`MetaAttr '${key}'`);
                expect(ps1).toContain(`$D\\${name}`);
            });
        });
    }
});
