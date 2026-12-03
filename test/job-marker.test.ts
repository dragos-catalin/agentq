import { describe, expect, it } from "vitest";
import { isAbandonedSpec } from "../cloud/spec-marker.mjs";

// A queue entry the client retired before any runner claimed it. The runner deletes a spec the instant it
// claims it, so without the marker an unclaimed entry survives and a later VM runs a job whose client has
// already written "no result" into the repository's ledger (job 20261126-081241-fda408 was left that way).
const spec = (extra: Record<string, unknown> = {}) =>
    Buffer.from(JSON.stringify({ v: 1, id: "20261203-112227-b2fa34", repo: "linear-a", ...extra }));

describe("abandoned queue specs", () => {
    it("retires a spec the client marked when it gave up", () => {
        expect(isAbandonedSpec(spec({ abandonedAt: "2026-12-03T11:22:00Z" }))).toBe(true);
    });

    it("runs a spec that carries no marker", () => {
        expect(isAbandonedSpec(spec())).toBe(false);
    });

    it("treats an unreadable body as a real job, never as abandoned", () => {
        // the fail-safe direction is always "run it": a parse accident must not make work disappear
        expect(isAbandonedSpec(Buffer.from("not json at all"))).toBe(false);
        expect(isAbandonedSpec(Buffer.from(""))).toBe(false);
        expect(isAbandonedSpec(undefined)).toBe(false);
        expect(isAbandonedSpec(null)).toBe(false);
    });

    it("treats an empty or false marker as not abandoned", () => {
        expect(isAbandonedSpec(spec({ abandonedAt: "" }))).toBe(false);
        expect(isAbandonedSpec(spec({ abandonedAt: false }))).toBe(false);
    });

    it("does not find the marker in an unrelated field", () => {
        expect(isAbandonedSpec(Buffer.from(JSON.stringify({ purpose: "abandonedAt" })))).toBe(false);
        expect(isAbandonedSpec(Buffer.from(JSON.stringify(["abandonedAt"])))).toBe(false);
    });
});
