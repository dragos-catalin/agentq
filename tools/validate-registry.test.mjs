#!/usr/bin/env node
// validate-registry suite. The point of these fixtures is NOT that a good registry passes -
// that is the easy half. It is that a BAD registry fails: `additionalProperties: false` and the
// required list are the two assertions this schema makes that a hand-written registry actually
// trips, and each is mutation-controlled below by building the document that must be rejected.
//
// Case 4 is the fail-closed arm: a schema that uses a keyword the validator does not implement
// must produce a FINDING, never a silent pass. Without it, adding `anyOf` to the schema would
// quietly turn every registry green.
//
// Run with EITHER runner, the same choice tracker-lint.test.mjs makes and for the same reason:
//   node --test tools/validate-registry.test.mjs   (the tools/ convention)
//   pnpm exec vitest run tools/validate-registry.test.mjs
// vitest does not pick up tools/*.test.mjs on its own - the project's `include` is
// test/**/*.test.ts plus a short by-name list - and the sibling node:test files would be reported
// as "No test suite found". So the runner is chosen at runtime from process.env.VITEST, and the
// teardown is bound to whichever name that runner exports.

import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { main } from "./validate-registry.mjs";

const runner = process.env.VITEST ? await import("vitest") : await import("node:test");
const test = runner.test;
const after = runner.after ?? runner.afterAll;

const roots = [];
function scratch() {
    const d = mkdtempSync(join(tmpdir(), "validate-registry-"));
    roots.push(d);
    return d;
}
after(() => {
    for (const d of roots) rmSync(d, { recursive: true, force: true });
});

function repoWith(registry, name = "repo") {
    const root = join(scratch(), name);
    mkdirSync(join(root, ".agentq"), { recursive: true });
    writeFileSync(join(root, ".agentq", "trackers.json"), JSON.stringify(registry, null, 2));
    return root;
}

const quiet = { log() {}, error() {} };

const GOOD = {
    version: 1,
    repo: "demo",
    trackers: [
        {
            id: "claims",
            file: "docs/tracker.csv",
            format: "csv",
            columns: { id: "ID", title: "Title", status: "Status" },
            status: { map: { VERIFIED: "done" } },
        },
    ],
};

test("a conforming registry validates", () => {
    const root = repoWith(GOOD);
    assert.equal(main(["--root", root], quiet), 0);
});

test("a registry carrying $schema validates (the four self-describing repos)", () => {
    const root = repoWith({ $schema: "https://codwen.com/schemas/tracker.schema.json", ...GOOD });
    assert.equal(main(["--root", root], quiet), 0);
});

test("an unexpected property is a finding, not ignored", () => {
    // Mutation control for `additionalProperties: false`: if the schema stopped advertising it,
    // this fixture would pass and the arm would go green for the wrong reason.
    const bad = { ...GOOD, oops: true };
    const root = repoWith(bad);
    assert.equal(main(["--root", root], quiet), 1);
});

test("a missing required key is a finding", () => {
    const { version, ...rest } = GOOD;
    const root = repoWith(rest);
    assert.equal(main(["--root", root], quiet), 1);
});

test("an unknown status token in the map is a finding", () => {
    const bad = {
        ...GOOD,
        trackers: [{ ...GOOD.trackers[0], status: { map: { VERIFIED: "done", MYSTERY: "nonsense" } } }],
    };
    const root = repoWith(bad);
    assert.equal(main(["--root", root], quiet), 1);
});

test("an unimplemented schema keyword FAILS CLOSED", () => {
    // The whole point: a schema the validator cannot fully evaluate must not read as OK.
    const root = repoWith(GOOD);
    const schemaRoot = scratch();
    const schemaPath = join(schemaRoot, "schema.json");
    writeFileSync(
        schemaPath,
        JSON.stringify({
            // `not` is deliberately still unimplemented: when `anyOf` was implemented this arm
            // started passing for the WRONG reason (anyOf is now supported), which is exactly the
            // kind of quiet drift the fail-closed rule exists to catch. Keep a keyword here that
            // is not in the ASSERTIONS set.
            $defs: { trackerRegistry: { type: "object", not: { required: ["nope"] } } },
        }),
    );
    assert.equal(main(["--root", root, "--schema", schemaPath], quiet), 1);
});
