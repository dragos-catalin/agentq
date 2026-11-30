// Tests for ledger.mjs - run with: node --test tools/ledger.test.mjs
//
// Every case drives the wrapper (and the real CLI) as CHILD PROCESSES, so what
// is asserted is the contract an agent actually depends on: the resolved CLI,
// the exit code, and what reaches stdout/stderr. Hermetic - no network; the
// temp repo's `add` uses --no-commit so nothing is pushed.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { join, dirname } from "node:path";
import { tmpdir } from "node:os";

const TOOLS = dirname(import.meta.filename);
const WRAPPER = join(TOOLS, "ledger.mjs");
// The source CLI on this machine; the wrapper resolves it, and E:\gh\standard
// existing is what makes these tests deterministic (no global install needed).
const CLI = "E:\\gh\\standard\\bin\\codwen.mjs";

// Run the wrapper under test with cwd = the temp repo, so the ledger CLI folds
// THAT repository's registry and ledger file.
function runWrapper(cwd, ...args) {
    const r = spawnSync(process.execPath, [WRAPPER, ...args], { cwd, encoding: "utf8" });
    return { code: r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
}

function runCli(cwd, ...args) {
    const r = spawnSync(process.execPath, [CLI, ...args], { cwd, encoding: "utf8" });
    return { code: r.status, stdout: r.stdout || "", stderr: r.stderr || "" };
}

// A throwaway git repo, because `codwen track init` writes a .gitattributes union
// rule and a default `track add` commits; the identity is set locally so the
// commit never depends on machine-wide git config.
function makeRepo() {
    const dir = mkdtempSync(join(tmpdir(), "ledger-wrapper-"));
    const git = (a) => spawnSync("git", a, { cwd: dir, encoding: "utf8" });
    git(["init", "-q"]);
    git(["config", "user.email", "ledger-test@example.com"]);
    git(["config", "user.name", "ledger test"]);
    return dir;
}

test("the wrapper resolves the real CLI; a repo with no ledger exits 2", () => {
    const dir = makeRepo();
    try {
        const r = runWrapper(dir, "track", "list");
        assert.equal(r.code, 2, `expected 2; got ${r.code} - ${r.stdout}${r.stderr}`);
        // A clear message FROM THE CLI proves resolution worked (not the wrapper's
        // own "CLI not found" path, which also exits 2).
        assert.match(r.stderr, /no track ledger found/);
        assert.doesNotMatch(r.stderr, /codwen CLI not found/);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});

test("wrapper forwards args verbatim: add then list prints the item key", () => {
    const dir = makeRepo();
    try {
        const init = runCli(dir, "track", "init", "--ledger", "t");
        assert.equal(init.code, 0, init.stderr);

        // The wrapper, with a flag VALUE containing a space - proof the args are
        // forwarded as an array, never re-parsed by a shell. --no-commit keeps it
        // hermetic; the record is still appended and folded.
        const add = runWrapper(dir, "track", "add", "--id", "ITEM-1", "--title", "First item", "--no-commit");
        assert.equal(add.code, 0, `expected 0; got ${add.code} - ${add.stdout}${add.stderr}`);
        assert.match(add.stdout, /ITEM-1/);

        const list = runWrapper(dir, "track", "list");
        assert.equal(list.code, 0, `expected 0; got ${list.code} - ${list.stdout}${list.stderr}`);
        assert.match(list.stdout, /ITEM-1/);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});

test("an unknown kind is refused", () => {
    const dir = makeRepo();
    try {
        const r = runWrapper(dir, "bogus", "list");
        assert.equal(r.code, 2, `expected 2; got ${r.code} - ${r.stdout}${r.stderr}`);
        assert.match(r.stderr, /unknown kind/);
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
});
