// Coverage tests for tracker-lint.mjs - the per-tracker status-map report.
// Run with EITHER runner:
//   node --test tools/tracker-lint.test.mjs            (the tools/ convention)
//   pnpm exec vitest run tools/tracker-lint.test.mjs   (the project's test script)
//
// The suite is deliberately runner-agnostic. vitest does not pick up
// tools/*.test.mjs on its own - the project's `include` is `test/**/*.test.ts`
// and there is no --include flag - and the sibling tools tests are node:test
// files that vitest reports as "No test suite found". So the runner is chosen at
// runtime from `process.env.VITEST`, and the teardown is bound to whichever name
// that runner exports (`after` in node:test, `afterAll` in vitest) - a static `import { test } from "vitest"`
// would break `node --test`, and a static node:test import is invisible to
// vitest). Everything else mirrors the sibling tools tests: the CLI is driven as
// a CHILD PROCESS against a throwaway repo in a temp directory, so what is
// asserted is the real contract - the exit code, the --json payload and the human
// line - not an in-process shortcut. The suite is listed by name in
// vitest.config.ts so vitest can see it without dragging the node:test siblings in.
//
// Non-vacuous proof: force the report to claim every token is mapped - in
// readTrackerFile's coverage build, replace the byToken `mapped` value with a
// literal `true` (or hard-code `unmapped: 0`) - and these fail:
//   * "names the exact unmapped token ..." on assert.equal(cov.unmapped, 1)
//   * "collapses ..." on assert.equal(cov.byToken.active.mapped, false)
//   * and both on the exit code, because the per-token finding is emitted from
//     the same predicate. Restore it and all pass again. Observed in this repo.
//
// Non-vacuous proof (the markdown reader and the index-driven --all, added
// 2026-11-29): three mutations, each caught by a named test below -
//   * resolve ONE header per file (records[0].fields) instead of one per table
//     -> "reads several markdown tables ..." fails on the 3-column table, whose
//        rows then carry the 5-column header's width;
//   * stop unescaping `\|` inside a cell -> the same test fails on the title of
//     the row that carries an escaped pipe (and its arity);
//   * make mdSegments accept every table instead of only the ones with the
//     mapped id column -> the "not a tracker" row appears as an item;
//   * inherit every root of the previous index -> "does not inherit a card that
//     only explains a missing mapping" fails with the unmapped sibling present;
//   * drop the pass-through loop that copies every declared optional field ->
//     "reads several markdown tables ..." fails on byId["F-01"].category, which
//     the wide table's Surface column supplies.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join, dirname, basename } from "node:path";
import { tmpdir } from "node:os";

const runner = process.env.VITEST ? await import("vitest") : await import("node:test");
const test = runner.test;
const after = runner.after ?? runner.afterAll;

const TOOL = join(dirname(import.meta.filename), "tracker-lint.mjs");
const dirs = [];

function makeRepo() {
    const d = mkdtempSync(join(tmpdir(), "tracker-lint-coverage-"));
    dirs.push(d);
    return d;
}

function run(...args) {
    const r = spawnSync(process.execPath, [TOOL, ...args], { encoding: "utf8" });
    return { code: r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
}

function runWithEnv(env, ...args) {
    const r = spawnSync(process.execPath, [TOOL, ...args], {
        encoding: "utf8",
        env: { ...process.env, ...env },
    });
    return { code: r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
}

// A markdown tracker mapping: several tables of different widths in one file,
// the title column spelled two ways (Item / Check), and a status vocabulary that
// needs patterns because it carries an argument.
function mdTracker(over = {}) {
    return {
        id: "fx",
        file: "t.md",
        format: "md",
        columns: {
            id: "ID",
            title: ["Item", "Check"],
            status: "Status",
            evidence: "Evidence",
            category: "Surface",
            decision: "Decision",
        },
        idPattern: "^(?:F|R)-\\d{2}$",
        status: {
            map: { done: "done", todo: "todo", wip: "in-progress" },
            patterns: [
                { match: "^done\\b", status: "done" },
                { match: "^blocked\\b", status: "blocked" },
            ],
        },
        ...over,
    };
}

function writeMdRepo(repo, md, tracker) {
    mkdirSync(join(repo, ".agentq"), { recursive: true });
    writeFileSync(join(repo, "t.md"), md, "utf8");
    writeFileSync(
        join(repo, ".agentq", "trackers.json"),
        JSON.stringify({ version: 1, repo: "fixture", trackers: [tracker] }, null, 2),
        "utf8",
    );
    return repo;
}

// A minimal valid mapping: one tracker, the three required columns, an idPattern
// that matches every fixture id (so no unrelated finding is produced), and the
// status vocabulary the case needs.
function writeRepo(repo, csv, statusMap) {
    mkdirSync(join(repo, ".agentq"), { recursive: true });
    writeFileSync(join(repo, "t.csv"), csv, "utf8");
    writeFileSync(
        join(repo, ".agentq", "trackers.json"),
        JSON.stringify(
            {
                repo: "fixture",
                trackers: [
                    {
                        id: "fx",
                        file: "t.csv",
                        columns: { id: "id", title: "title", status: "status" },
                        idPattern: "^A-\\d+$",
                        status: { map: statusMap },
                    },
                ],
            },
            null,
            2,
        ),
        "utf8",
    );
    return repo;
}

after(() => {
    for (const d of dirs) rmSync(d, { recursive: true, force: true });
});

test("coverage counts distinct tokens and proves every one is mapped", () => {
    const repo = writeRepo(makeRepo(), "id,title,status\nA-1,one,done\nA-2,two,review\nA-3,three,done\n", {
        done: "done",
        review: "review",
    });
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 0, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    const cov = entry.trackers[0].coverage;
    assert.equal(cov.rows, 3);
    assert.equal(cov.tokens, 2);
    assert.equal(cov.mapped, 2);
    assert.equal(cov.unmapped, 0);
    assert.deepEqual(cov.byToken, { done: { rows: 2, mapped: true }, review: { rows: 1, mapped: true } });
    assert.equal(entry.drift.length, 0, JSON.stringify(entry.drift));

    const human = run("--root", repo);
    assert.equal(human.code, 0, human.stderr + human.stdout);
    assert.match(human.stdout, /tracker fx: 3 row\(s\), 2 token\(s\), 2 mapped, 0 unmapped \(done=2, review=1\)/);
});

test("names the exact unmapped token and counts it in the exit code", () => {
    const repo = writeRepo(makeRepo(), "id,title,status\nA-1,one,active\n", { done: "done" });
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 1, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    const cov = entry.trackers[0].coverage;
    assert.equal(cov.rows, 1);
    assert.equal(cov.tokens, 1);
    assert.equal(cov.mapped, 0);
    assert.equal(cov.unmapped, 1);
    assert.equal(cov.byToken.active.mapped, false);
    assert.equal(cov.byToken.active.rows, 1);

    const unmapped = entry.drift.filter((d) => d.kind === "unmapped-status");
    assert.equal(unmapped.length, 1);
    assert.equal(unmapped[0].ref, "A-1");
    assert.match(unmapped[0].detail, /status 'active' has no mapping; map it to one of/);

    const human = run("--root", repo);
    assert.equal(human.code, 1, human.stderr + human.stdout);
    assert.match(human.stdout, /tracker fx: 1 row\(s\), 1 token\(s\), 0 mapped, 1 unmapped \(active=1\)/);
    assert.match(human.stdout, /drift: \[unmapped-status\] fx A-1 - status 'active' has no mapping/);
});

test("collapses a token repeated across rows into ONE finding with its row count", () => {
    const repo = writeRepo(
        makeRepo(),
        "id,title,status\nA-1,one,active\nA-2,two,active\nA-3,three,active\nA-4,four,done\n",
        { done: "done" },
    );
    const r = run("--root", repo, "--json");
    // One finding, not three: the exit code is the number of DISTINCT problems.
    assert.equal(r.code, 1, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    const cov = entry.trackers[0].coverage;
    assert.equal(cov.rows, 4);
    assert.equal(cov.tokens, 2);
    assert.equal(cov.mapped, 1);
    assert.equal(cov.unmapped, 1);
    assert.deepEqual(cov.byToken.active, { rows: 3, mapped: false });
    assert.deepEqual(cov.byToken.done, { rows: 1, mapped: true });

    const unmapped = entry.drift.filter((d) => d.kind === "unmapped-status");
    assert.equal(unmapped.length, 1, "a repeated token must collapse to one finding");
    assert.equal(unmapped[0].ref, "A-1", "the finding points at the first row that carried the token");
    assert.match(unmapped[0].detail, /status 'active' has no mapping in 3 rows; map it to one of/);

    const human = run("--root", repo);
    assert.match(human.stdout, /tracker fx: 4 row\(s\), 2 token\(s\), 1 mapped, 1 unmapped \(active=3, done=1\)/);
});

test("--no-coverage quiets only the human lines; findings and exit code are unchanged", () => {
    const repo = writeRepo(makeRepo(), "id,title,status\nA-1,one,active\n", { done: "done" });
    const human = run("--root", repo, "--no-coverage");
    assert.equal(human.code, 1, human.stderr + human.stdout);
    assert.doesNotMatch(human.stdout, /tracker fx:/);
    assert.match(human.stdout, /drift: \[unmapped-status\] fx A-1/);

    const js = run("--root", repo, "--no-coverage", "--json");
    assert.equal(js.code, 1);
    assert.equal(JSON.parse(js.stdout).trackers[0].coverage.unmapped, 1);
});

test("a declared tracker that does not exist reports empty coverage, not a missing field", () => {
    const repo = makeRepo();
    mkdirSync(join(repo, ".agentq"), { recursive: true });
    writeFileSync(
        join(repo, ".agentq", "trackers.json"),
        JSON.stringify({
            repo: "fixture",
            trackers: [
                {
                    id: "fx",
                    file: "gone.csv",
                    columns: { id: "id", title: "title", status: "status" },
                    status: { map: {} },
                },
            ],
        }),
        "utf8",
    );
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 1, r.stderr + r.stdout);
    assert.deepEqual(JSON.parse(r.stdout).trackers[0].coverage, {
        rows: 0,
        tokens: 0,
        mapped: 0,
        unmapped: 0,
        byToken: {},
    });
    const human = run("--root", repo);
    assert.match(human.stdout, /tracker fx: 0 row\(s\), 0 token\(s\), 0 mapped, 0 unmapped$/m);
});

test("reads several markdown tables of different widths, groups by heading, unescapes a pipe", () => {
    const md = [
        "# Fixture tracker",
        "",
        "A prose line with a | pipe that is not a table.",
        "",
        "## 0. Foundations",
        "",
        "| ID | Item | Surface | Decision | Status | Evidence |",
        "|---|---|---|---|---|---|",
        "| F-01 | First thing | C | adopt | done | `a.txt` |",
        "| F-02 | Second thing | D | defer | todo | |",
        "",
        "## 1. Checks",
        "",
        "| ID | Check | Status |",
        "|---|---|---|",
        "| R-01 | Every row above is proven | todo |",
        "",
        "## 2. Not a tracker",
        "",
        "| Name | Value |",
        "|---|---|",
        "| zeta | 1 |",
        "",
        "## 3. Rich statuses",
        "",
        "| ID | Item | Status | Evidence |",
        "|---|---|---|---|",
        "| F-03 | Shipped but unbuilt | done (unbuilt) | |",
        "| F-04 | Waiting on someone | blocked(Apple entitlement) | |",
        "| F-05 | In flight | wip | |",
        "| F-06 | A cell with an escaped pipe a\\|b inside | done | |",
        "",
    ].join("\n");
    const repo = writeMdRepo(makeRepo(), md, mdTracker());

    const r = run("--root", repo, "--json");
    assert.equal(r.code, 0, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    assert.equal(entry.drift.length, 0, JSON.stringify(entry.drift));
    const items = entry.trackers[0].items;
    const byId = Object.fromEntries(items.map((i) => [i.id, i]));

    // Both tracker tables are read (5 columns and 3 columns), the checklist row
    // is found through its own `Check` header, and the row whose cell carries an
    // escaped pipe is ONE row with a literal pipe in its title - not two.
    assert.equal(items.length, 7, JSON.stringify(items.map((i) => i.id)));
    assert.equal(byId["R-01"].title, "Every row above is proven");
    assert.match(byId["F-06"].title, /escaped pipe a\|b inside/);
    assert.equal(byId["F-01"].group, "0. Foundations");
    assert.equal(byId["R-01"].group, "1. Checks");
    assert.equal(byId["F-03"].group, "3. Rich statuses");
    assert.equal(byId["F-01"].category, "C", "a mapped column that only the wide table has is still read");
    assert.equal(byId["F-02"].category, "D", "the same field is read per table, from that table's own header");
    assert.equal(
        byId["F-01"].decision,
        "adopt",
        "every declared optional field is copied through, not only the two the reader knew",
    );
    assert.equal(
        byId["F-03"].decision,
        undefined,
        "a declared field absent from a table's header is simply not present",
    );
    assert.equal(byId["F-01"].evidence, "`a.txt`");

    // The `## 2. Not a tracker` table has no id column, so it contributes no
    // row at all rather than a phantom item called zeta.
    assert.equal(byId["zeta"], undefined, "a table without the mapped id column is not a tracker");

    // A status with an argument maps through the declared pattern, and the raw
    // token is what the coverage report names.
    assert.equal(byId["F-03"].status, "done");
    assert.equal(byId["F-04"].status, "blocked");
    assert.equal(byId["F-05"].status, "in-progress");
    const cov = entry.trackers[0].coverage;
    assert.equal(cov.rows, 7);
    assert.equal(cov.unmapped, 0, JSON.stringify(cov.byToken));
    assert.equal(cov.byToken["done (unbuilt)"].mapped, true);
    assert.equal(cov.byToken["blocked(Apple entitlement)"].mapped, true);
});

test("checks arity against the table the row belongs to, not the first table in the file", () => {
    const md = [
        "## 0. First",
        "",
        "| ID | Item | Status |",
        "|---|---|---|",
        "| F-01 | fine | done |",
        "",
        "## 1. Second",
        "",
        "| ID | Item | Surface | Status |",
        "|---|---|---|---|",
        "| F-02 | one cell too many | C | done | extra |",
        "",
    ].join("\n");
    const repo = writeMdRepo(makeRepo(), md, mdTracker());

    const r = run("--root", repo, "--json");
    assert.equal(r.code, 1, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    const arity = entry.drift.filter((d) => d.kind === "arity");
    assert.equal(arity.length, 1, JSON.stringify(entry.drift));
    assert.equal(arity[0].ref, "line 11");
    assert.match(arity[0].detail, /row has 5 columns, expected 4/);
    assert.equal(entry.trackers[0].items.length, 2);
});

test("an unmapped markdown status is still a finding, named once per distinct token", () => {
    const md = ["| ID | Item | Status |", "|---|---|---|", "| F-01 | one | shipped |", "| F-02 | two | shipped |"].join(
        "\n",
    );
    const repo = writeMdRepo(makeRepo(), md, mdTracker());
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 1, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    const unmapped = entry.drift.filter((d) => d.kind === "unmapped-status");
    assert.equal(unmapped.length, 1);
    assert.match(unmapped[0].detail, /status 'shipped' has no mapping in 2 rows/);
    assert.equal(entry.trackers[0].coverage.unmapped, 1);
});

test("a markdown file whose tables all lack the id column reports one finding, not one per table", () => {
    const md = ["| Name | Value |", "|---|---|", "| a | 1 |", "", "| Other | Thing |", "|---|---|", "| b | 2 |"].join(
        "\n",
    );
    const repo = writeMdRepo(makeRepo(), md, mdTracker());
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 1, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    const missing = entry.drift.filter((d) => d.kind === "missing-column");
    assert.equal(missing.length, 1, JSON.stringify(entry.drift));
    assert.match(missing[0].detail, /no table in t\.md has a 'ID' column/);
    assert.equal(entry.trackers[0].items.length, 0);
});

test("--all refreshes what is indexed, adopts a newly mapped sibling, and does not inherit a bare card", () => {
    const parent = makeRepo();
    const tracked = join(parent, "a");
    const bare = join(parent, "b");
    const grown = join(parent, "c");
    for (const d of [tracked, bare, grown]) mkdirSync(d, { recursive: true });
    // A .git is what makes the unscanned sibling eligible for a root-issue card
    // in the first place, so without it this test could not catch an inherited
    // card: the guard being tested is the inheritance rule, not the .git check.
    mkdirSync(join(bare, ".git"), { recursive: true });
    writeRepo(tracked, "id,title,status\nA-1,one,done\n", { done: "done" });
    writeRepo(grown, "id,title,status\nA-2,two,todo\n", { todo: "todo" });

    const state = join(parent, "state");
    mkdirSync(join(state, "trackers"), { recursive: true });
    writeFileSync(
        join(state, "trackers", "index.json"),
        JSON.stringify({
            version: 1,
            generatedAt: "2026-01-01T00:00:00.000Z",
            repos: [
                {
                    repo: "a",
                    root: tracked,
                    trackers: [{ id: "fx", file: "t.csv", items: [{ id: "A-1" }] }],
                    drift: [],
                },
                { repo: "b", root: bare, rootIssue: "mapping-missing-at-root", trackers: [], drift: [] },
            ],
        }),
        "utf8",
    );

    const r = runWithEnv({ AGENTQ_HOME: state }, "--scan", "--all", "--json");
    assert.equal(r.code, 0, r.stderr + r.stdout);
    const index = JSON.parse(r.stdout);
    const names = index.repos.map((x) => basename(x.root)).sort();
    assert.deepEqual(names, ["a", "c"], `expected the tracked repo and the grown sibling, got ${names.join(", ")}`);
    assert.equal(
        index.repos.some((x) => x.rootIssue),
        false,
        "a card that only explains a missing mapping must not be inherited by --all",
    );
});

// ---- ledgers (.agentq/ledgers.json) ---------------------------------------
//
// A repo may declare append-only ledgers beside (or instead of) a CSV/Markdown
// tracker. The scan folds each `*.ledger.jsonl` into the index entry with the
// SAME readLedger + fold engine the writer uses, so the index and a fresh fold
// cannot disagree. Non-vacuous proof: make scanLedgers return [] unconditionally
// and the three tests below fail (no ledgers array / wrong countsByStatus).

// A real ULID shape (Crockford base32, no I/L/O/U): readLedger rejects a record
// whose id is not one, and the fold sorts by it, so a fake id would test nothing.
const ULID_A = "01JQ8Z3M5W7T0P2QD8N6R4VAHB";
const ULID_B = "01JQ8Z3M5W7T0P2QD8N6R4VAHC";
const ULID_C = "01JQ8Z3M5W7T0P2QD8N6R4VAHD";

function rec(id, op, key, set) {
    return JSON.stringify({ v: 1, id, ts: "2026-11-30T12:00:00.000Z", by: "test", op, key, ...(set ? { set } : {}) });
}

// Declare ONE ledger in `.agentq/ledgers.json` and write its records.
function writeLedger(repo, def, lines) {
    mkdirSync(join(repo, ".agentq"), { recursive: true });
    writeFileSync(
        join(repo, ".agentq", "ledgers.json"),
        JSON.stringify({ version: 1, ledgers: [def] }, null, 2),
        "utf8",
    );
    const file = join(repo, def.path);
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, `${lines.join("\n")}\n`, "utf8");
    return repo;
}

test("folds a ledger into the repo index entry when there is no tracker mapping", () => {
    const repo = makeRepo();
    writeLedger(repo, { id: "lg", kind: "tracker", path: "docs/FX.ledger.jsonl" }, [
        rec(ULID_A, "add", "FX-1", { title: "one", status: "todo", group: "G" }),
        rec(ULID_B, "add", "FX-2", { title: "two", status: "todo" }),
        rec(ULID_C, "close", "FX-1"),
    ]);
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 0, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    assert.equal(entry.trackers.length, 0, "there is no CSV tracker here");
    assert.ok(Array.isArray(entry.ledgers), "the entry carries a ledgers array");
    assert.equal(entry.ledgers.length, 1);
    const led = entry.ledgers[0];
    assert.equal(led.id, "lg");
    assert.equal(led.kind, "tracker");
    assert.equal(led.path, "docs/FX.ledger.jsonl");
    assert.deepEqual(led.countsByStatus, { done: 1, todo: 1 });
    const byKey = Object.fromEntries(led.items.map((i) => [i.key, i]));
    assert.equal(byKey["FX-1"].status, "done", "the close record folds into the last state");
    assert.equal(byKey["FX-2"].status, "todo");
    assert.deepEqual(led.findings, [], "a clean ledger has no findings");
});

test("folds ledgers beside a CSV tracker and leaves the trackers array unchanged", () => {
    const repo = writeRepo(makeRepo(), "id,title,status\nA-1,one,done\n", { done: "done" });
    writeLedger(repo, { id: "lg", kind: "handoff", path: "handoff.jsonl" }, [
        rec(ULID_A, "add", "H-1", { title: "hand off", status: "todo" }),
    ]);
    const r = run("--root", repo, "--json");
    assert.equal(r.code, 0, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    // The CSV tracker is untouched: same single tracker, same single item.
    assert.equal(entry.trackers.length, 1);
    assert.equal(entry.trackers[0].items.length, 1);
    assert.equal(entry.trackers[0].items[0].id, "A-1");
    // The ledger rides beside it in the same entry.
    assert.equal(entry.ledgers.length, 1);
    assert.equal(entry.ledgers[0].kind, "handoff");
    assert.deepEqual(entry.ledgers[0].countsByStatus, { todo: 1 });
    assert.equal(entry.ledgers[0].items[0].key, "H-1");
});

test("a torn ledger line is a reported finding, never a silent drop", () => {
    const repo = makeRepo();
    writeLedger(repo, { id: "lg", kind: "memory", path: "m.jsonl" }, [
        rec(ULID_A, "add", "M-1", { status: "todo" }),
        "{ this is not a record }",
    ]);
    const r = run("--root", repo, "--json");
    // A ledger finding does not leak into the tracker drift (which keeps its
    // shape), so the exit code stays 0; the finding lives on the ledger entry.
    assert.equal(r.code, 0, r.stderr + r.stdout);
    const entry = JSON.parse(r.stdout);
    assert.equal(entry.ledgers[0].items.length, 1, "the good line still folds");
    assert.equal(entry.ledgers[0].findings.length, 1);
    assert.equal(entry.ledgers[0].findings[0].kind, "malformed");
});
