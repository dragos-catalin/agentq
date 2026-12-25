import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { fsTransport, runOnce, SPEC_VERSIONS } from "../cloud/runner-agent.mjs";

// Lane spec v2 (2026-12-19): the REAL runner (cloud/runner-agent.mjs) against the filesystem transport, end to
// end, with a real git client repo, bundle and patch built exactly the way ps/bin/agentq-cloud.ps1 builds them.
// What is pinned: every result is bound to the job id + exact sha + delta digest + resulting tree; a delta or
// tree the client did not send is REFUSED before the command runs (exit 65, proven with a marker file); an
// unknown spec version is refused (exit 64); a published result is never overwritten; exactly one claimer
// wins; importing the module starts nothing, running it directly does.
const here = path.dirname(fileURLToPath(import.meta.url));
const runnerPath = path.resolve(here, "..", "cloud", "runner-agent.mjs");
const runnerUrl = pathToFileURL(runnerPath).href;

// A git hook exports GIT_DIR / GIT_INDEX_FILE: inherited by the runner's own git calls they would point
// `git -C <checkout>` at the repository running the tests. Nothing here may touch anything but its temp root.
for (const k of [
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
]) {
    delete process.env[k];
}
const gitEnv: NodeJS.ProcessEnv = {
    ...process.env,
    GIT_AUTHOR_NAME: "runner-test",
    GIT_AUTHOR_EMAIL: "runner-test@example.invalid",
    GIT_COMMITTER_NAME: "runner-test",
    GIT_COMMITTER_EMAIL: "runner-test@example.invalid",
};
const git = (cwd: string, args: string[], env: NodeJS.ProcessEnv = gitEnv): string =>
    execFileSync("git", ["-C", cwd, ...args], { env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
const sha256 = (b: Buffer | string): string => crypto.createHash("sha256").update(b).digest("hex");

interface Result {
    v: number;
    id: string;
    exit: number;
    specV: unknown;
    sha: string | null;
    deltaDigest: string | null;
    tree: string | null;
    host: string;
    cancelled?: boolean;
    reason?: string;
    logComplete?: boolean;
    mismatch?: {
        tree?: { expected: string; actual: string | null };
        deltaDigest?: { expected: string; actual: string };
        untracked?: { count: number; sample: string[] };
    };
}
interface Submitted {
    id: string;
    sha: string;
    tree: string;
    digest: string;
    marker: string;
}

let tmpRoot = "";
beforeAll(() => {
    tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "agentq-runner-fs-"));
});
afterAll(() => {
    // git writes its objects read-only; rmSync's force handles that on Windows as well.
    if (tmpRoot) fs.rmSync(tmpRoot, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
});

let seq = 0;
// A lane: one FS root (the "bucket"), its checkouts and its scratch, all under the test's temp root.
function lane(name: string) {
    const base = path.join(tmpRoot, name);
    const fsRoot = path.join(base, "root");
    fs.mkdirSync(fsRoot, { recursive: true });
    const opts = {
        jobs: path.join(base, "work"),
        tmp: path.join(base, "scratch"),
        name: `host-${name}`,
        cleanKeep: [],
    };
    return { base, fsRoot, opts, transport: fsTransport(fsRoot) };
}

// The client: a committed base plus working-tree changes of every kind the delta carries.
function clientRepo(dir: string): string {
    fs.mkdirSync(dir, { recursive: true });
    git(dir, ["init", "-q"]);
    git(dir, ["config", "core.autocrlf", "false"]);
    fs.writeFileSync(path.join(dir, "a.txt"), "base\n");
    fs.writeFileSync(path.join(dir, "gone.txt"), "deleted by the delta\n");
    fs.writeFileSync(path.join(dir, "bin.dat"), Buffer.from([0, 1, 2, 3, 255, 0, 10, 13]));
    git(dir, ["add", "-A"]);
    git(dir, ["commit", "-q", "-m", "base"]);
    fs.writeFileSync(path.join(dir, "a.txt"), "patched by the client\n");
    fs.rmSync(path.join(dir, "gone.txt"));
    fs.writeFileSync(path.join(dir, "bin.dat"), Buffer.from([9, 9, 0, 3, 255, 0, 10, 13, 7]));
    fs.writeFileSync(path.join(dir, "new.txt"), "untracked on the client, so it travels in the delta\n");
    // A NEW file under a path the runner keeps warm (`target` is never cleaned): it must still be in the tree.
    fs.mkdirSync(path.join(dir, "target"), { recursive: true });
    fs.writeFileSync(path.join(dir, "target", "gen.txt"), "generated, but part of the work\n");
    return dir;
}

// Submit like ps/bin/agentq-cloud.ps1: ONE read of HEAD; the patch is the temp-index delta against that sha;
// expectTree is the same temp index's tree; deltaDigest is the sha256 of the exact patch bytes (of empty input
// when there is no patch); the spec lands LAST, under a dot-name renamed into queue/.
function submit(fsRoot: string, client: string, spec: Record<string, unknown> = {}): Submitted {
    seq++;
    const id = `20261219-${String(100000 + seq)}-${crypto.randomBytes(3).toString("hex")}`;
    const sha = git(client, ["rev-parse", "HEAD"]).trim();
    const jobDir = path.join(fsRoot, "jobs", id);
    fs.mkdirSync(jobDir, { recursive: true });
    git(client, ["bundle", "create", "-q", path.join(jobDir, "bundle"), "HEAD"]);
    const ix = path.join(jobDir, ".client-index");
    const env = { ...gitEnv, GIT_INDEX_FILE: ix };
    git(client, ["read-tree", sha], env);
    git(client, ["add", "-A"], env);
    const patchFile = path.join(jobDir, "patch");
    git(client, ["diff", "--cached", "--binary", "--no-color", "--no-ext-diff", `--output=${patchFile}`, sha], env);
    const tree = git(client, ["write-tree"], env).trim();
    fs.rmSync(ix, { force: true });
    const patch = fs.readFileSync(patchFile);
    if (!patch.length) fs.rmSync(patchFile);
    const marker = path.join(fsRoot, "..", `marker-${id}.txt`);
    const body = {
        v: 2,
        id,
        repo: "demo",
        sha,
        bundle: true,
        patch: patch.length > 0,
        // reads the PATCHED file, so the marker proves which tree the command ran on, and exits 7
        cmd: 'cat a.txt >> "$DEVCLOUD_TEST_MARKER" && exit 7',
        argv: ["Get-Content -Raw a.txt | Add-Content -LiteralPath $env:DEVCLOUD_TEST_MARKER -NoNewline; exit 7"],
        env: { DEVCLOUD_TEST_MARKER: marker },
        timeoutSec: 300,
        noInstall: true,
        deltaDigest: sha256(patch),
        expectTree: tree,
        ...spec,
    };
    queue(fsRoot, id, JSON.stringify(body));
    return { id, sha, tree, digest: sha256(patch), marker };
}
function queue(fsRoot: string, id: string, text: string): void {
    const q = path.join(fsRoot, "queue");
    fs.mkdirSync(q, { recursive: true });
    fs.writeFileSync(path.join(q, `.${id}.json`), text);
    fs.renameSync(path.join(q, `.${id}.json`), path.join(q, `${id}.json`));
}
const readResult = (fsRoot: string, id: string): Result =>
    JSON.parse(fs.readFileSync(path.join(fsRoot, "jobs", id, "result.json"), "utf8")) as Result;
const readLog = (fsRoot: string, id: string): string => fs.readFileSync(path.join(fsRoot, "jobs", id, "log"), "utf8");

// A child node process with a clean environment and a bounded life.
function nodeChild(
    args: string[],
    env: NodeJS.ProcessEnv,
    onLine?: (line: string) => void,
): Promise<{ code: number | null; out: string }> {
    return new Promise((resolve, reject) => {
        const p = spawn(process.execPath, args, { env, stdio: ["ignore", "pipe", "pipe"], windowsHide: true });
        let out = "";
        const timer = setTimeout(() => {
            p.kill();
            reject(new Error(`child timed out: ${out}`));
        }, 90_000);
        const take = (d: Buffer) => {
            const s = d.toString();
            out += s;
            if (onLine) for (const l of s.split(/\r?\n/)) if (l) onLine(l);
        };
        p.stdout.on("data", take);
        p.stderr.on("data", take);
        p.on("error", (e) => {
            clearTimeout(timer);
            reject(e);
        });
        p.on("close", (code) => {
            clearTimeout(timer);
            resolve({ code, out });
        });
    });
}

describe("runner-agent on the fs transport (lane spec v2)", () => {
    it("runs a v2 job on exactly the submitted work and binds the result to it", { timeout: 180_000 }, async () => {
        const L = lane("e2e");
        const client = clientRepo(path.join(L.base, "client"));
        // A first run (sha only, no delta) makes the checkout warm. Then a previous job's leftovers are planted
        // in it: warm caches (kept by `git clean`, and NOT gitignored by this repo) and junk the clean removes.
        const warm = submit(L.fsRoot, client, { v: 1, patch: false, deltaDigest: undefined, expectTree: undefined });
        expect((await runOnce(L.transport, L.opts)).state).toBe("ran");
        expect(readResult(L.fsRoot, warm.id)).toMatchObject({
            exit: 7,
            specV: 1,
            sha: warm.sha,
            deltaDigest: sha256(""),
        });
        expect(fs.readFileSync(warm.marker, "utf8")).toBe("base\n");
        const checkout = path.join(L.opts.jobs, "demo");
        fs.mkdirSync(path.join(checkout, "node_modules", "pkg"), { recursive: true });
        fs.writeFileSync(path.join(checkout, "node_modules", "pkg", "index.js"), "warm\n");
        fs.mkdirSync(path.join(checkout, "target", "debug"), { recursive: true });
        fs.writeFileSync(path.join(checkout, "target", "debug", "app.bin"), "warm\n");
        fs.writeFileSync(path.join(checkout, "junk.txt"), "the clean removes this\n");

        const job = submit(L.fsRoot, client);
        const out = await runOnce(L.transport, L.opts);
        expect(out).toEqual({ state: "ran", id: job.id, exit: 7 });
        const r = readResult(L.fsRoot, job.id);
        expect(r.v).toBe(1);
        expect(r.id).toBe(job.id);
        expect(r.exit).toBe(7);
        expect(r.specV).toBe(2);
        expect(r.sha).toBe(job.sha);
        expect(r.deltaDigest).toBe(job.digest);
        // the warm caches did not leak into the tree, the patch-added target/gen.txt did not fall out of it
        expect(r.tree).toBe(job.tree);
        expect(r.host).toBe(L.opts.name);
        expect(r.reason).toBeUndefined();
        // the command ran on the patched tree
        expect(fs.readFileSync(job.marker, "utf8")).toBe("patched by the client\n");
        expect(fs.existsSync(path.join(checkout, "target", "debug", "app.bin"))).toBe(true);
        expect(fs.existsSync(path.join(checkout, "junk.txt"))).toBe(false);
        expect(readLog(L.fsRoot, job.id)).toContain(`[devcloud] attest sha ${job.sha}`);
        // the claim moved the spec: nothing is left in the queue, the claimed copy is kept
        expect(fs.readdirSync(path.join(L.fsRoot, "queue"))).toEqual([]);
        expect(fs.existsSync(path.join(L.fsRoot, "claimed", `${job.id}.json`))).toBe(true);
        // the checkout's own index and object store were not used for the attestation
        expect(git(checkout, ["status", "--porcelain", "--untracked-files=no"])).toContain(" M a.txt");
        expect((await runOnce(L.transport, L.opts)).state).toBe("empty");
    });

    it(
        "refuses a checkout whose tree is not expectTree: exit 65 and the command never runs",
        { timeout: 120_000 },
        async () => {
            const L = lane("tree");
            const client = clientRepo(path.join(L.base, "client"));
            const base = git(client, ["rev-parse", "HEAD^{tree}"]).trim();
            // a stale expectation: the tree WITHOUT the delta
            const job = submit(L.fsRoot, client, { expectTree: base });
            expect((await runOnce(L.transport, L.opts)).exit).toBe(65);
            const r = readResult(L.fsRoot, job.id);
            expect(r.exit).toBe(65);
            expect(r.reason).toBe("tree mismatch");
            expect(r.mismatch?.tree).toEqual({ expected: base, actual: job.tree });
            expect(r.tree).toBe(job.tree);
            expect(r.sha).toBe(job.sha);
            expect(fs.existsSync(job.marker)).toBe(false);
            const log = readLog(L.fsRoot, job.id);
            expect(log).toContain("REFUSED (tree mismatch)");
            expect(log).not.toContain("[devcloud] run on");
        },
    );

    it("refuses a delta that is not the one the client sent, before applying it", { timeout: 120_000 }, async () => {
        const L = lane("digest");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client, { deltaDigest: sha256("some other delta") });
        expect((await runOnce(L.transport, L.opts)).exit).toBe(65);
        const r = readResult(L.fsRoot, job.id);
        expect(r.reason).toBe("delta digest mismatch");
        expect(r.mismatch?.deltaDigest).toEqual({ expected: sha256("some other delta"), actual: job.digest });
        expect(r.deltaDigest).toBe(job.digest);
        expect(fs.existsSync(job.marker)).toBe(false);
        // the patch was never applied to the checkout
        expect(fs.readFileSync(path.join(L.opts.jobs, "demo", "a.txt"), "utf8")).toBe("base\n");
    });

    it(
        "refuses a spec version it does not know (exit 64), without touching a checkout",
        { timeout: 60_000 },
        async () => {
            expect(SPEC_VERSIONS).toEqual([1, 2]);
            const L = lane("version");
            const client = clientRepo(path.join(L.base, "client"));
            const future = submit(L.fsRoot, client, { v: 3 });
            expect((await runOnce(L.transport, L.opts)).exit).toBe(64);
            const r = readResult(L.fsRoot, future.id);
            expect(r).toMatchObject({ exit: 64, reason: "unsupported spec version", specV: 3, sha: null, tree: null });
            const none = submit(L.fsRoot, client, { v: undefined });
            expect((await runOnce(L.transport, L.opts)).exit).toBe(64);
            expect(readResult(L.fsRoot, none.id)).toMatchObject({ exit: 64, specV: null });
            // not JSON at all: still a result (under the queue entry's name), never a crashed runner
            queue(L.fsRoot, "20261219-000000-badbad", "{ not json");
            expect(await runOnce(L.transport, L.opts)).toEqual({
                state: "ran",
                id: "20261219-000000-badbad",
                exit: 64,
            });
            expect(readResult(L.fsRoot, "20261219-000000-badbad").reason).toBe("unreadable spec");
            expect(fs.existsSync(future.marker) || fs.existsSync(none.marker)).toBe(false);
            expect(fs.existsSync(path.join(L.opts.jobs, "demo"))).toBe(false);
        },
    );

    it("never overwrites a result that is already published", { timeout: 60_000 }, async () => {
        const L = lane("dup");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client, { v: 9 });
        const first = JSON.stringify({ v: 1, id: job.id, exit: 0, note: "published first" });
        expect(await L.transport.create(`jobs/${job.id}/result.json`, first)).toBe(true);
        expect(await L.transport.create(`jobs/${job.id}/result.json`, "{}")).toBe(false);
        // the runner's own write (a 64 refusal here) is the second writer: it is refused, the first stays
        expect(await runOnce(L.transport, L.opts)).toEqual({ state: "ran", id: job.id, exit: 64 });
        expect(fs.readFileSync(path.join(L.fsRoot, "jobs", job.id, "result.json"), "utf8")).toBe(first);
    });

    it("keeps v1 semantics: v2 fields on a v1 spec are reported, never enforced", { timeout: 120_000 }, async () => {
        const L = lane("v1");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client, { v: 1, expectTree: "0".repeat(40), deltaDigest: sha256("x") });
        expect((await runOnce(L.transport, L.opts)).exit).toBe(7);
        const r = readResult(L.fsRoot, job.id);
        expect(r).toMatchObject({ exit: 7, specV: 1, sha: job.sha, deltaDigest: job.digest, tree: job.tree });
        expect(fs.readFileSync(job.marker, "utf8")).toBe("patched by the client\n");
    });

    it(
        "applies a delta that ADDS a file a previous job left under a kept path, and keeps the rest of the cache",
        { timeout: 180_000 },
        async () => {
            // `git clean` keeps target/, so the copy of target/gen.txt the FIRST job's delta created is still on the
            // disk when the second delta adds the same path again: `git apply` refused the whole delta (exit 1).
            const L = lane("kept");
            const client = clientRepo(path.join(L.base, "client"));
            const first = submit(L.fsRoot, client);
            expect((await runOnce(L.transport, L.opts)).exit).toBe(7);
            expect(readResult(L.fsRoot, first.id).tree).toBe(first.tree);
            const checkout = path.join(L.opts.jobs, "demo");
            expect(fs.existsSync(path.join(checkout, "target", "gen.txt"))).toBe(true);
            // the first job's build output under the same kept path: the warm cache that must survive
            fs.mkdirSync(path.join(checkout, "target", "debug"), { recursive: true });
            fs.writeFileSync(path.join(checkout, "target", "debug", "app.bin"), "warm\n");
            // the client edits the file, still untracked: the next delta adds it again, with other content
            fs.writeFileSync(path.join(client, "target", "gen.txt"), "generated again, differently\n");
            const second = submit(L.fsRoot, client, {
                cmd: 'cat target/gen.txt >> "$DEVCLOUD_TEST_MARKER" && exit 7',
                argv: [
                    "Get-Content -Raw target/gen.txt | Add-Content -LiteralPath $env:DEVCLOUD_TEST_MARKER -NoNewline; exit 7",
                ],
            });
            expect(second.tree).not.toBe(first.tree);
            expect(await runOnce(L.transport, L.opts)).toEqual({ state: "ran", id: second.id, exit: 7 });
            const r = readResult(L.fsRoot, second.id);
            expect(r).toMatchObject({ exit: 7, sha: second.sha, deltaDigest: second.digest, tree: second.tree });
            expect(fs.readFileSync(second.marker, "utf8")).toBe("generated again, differently\n");
            expect(fs.readFileSync(path.join(checkout, "target", "debug", "app.bin"), "utf8")).toBe("warm\n");
            expect(readLog(L.fsRoot, second.id)).toContain("removed 1 stale copy(ies) of path(s) this delta adds");
        },
    );

    it(
        "ends with 125 and starts nothing more when a cancel lands between two steps",
        { timeout: 120_000 },
        async () => {
            // While the runner fetches the delta no child runs, so the cancel watcher has nothing to kill: it used
            // to throw on killTree(null) - an unhandled rejection that takes the agent down - and the job ran on.
            const L = lane("cancel");
            const client = clientRepo(path.join(L.base, "client"));
            const job = submit(L.fsRoot, client);
            const logFile = path.join(L.fsRoot, "jobs", job.id, "log");
            const watcherFired = () =>
                fs.existsSync(logFile) && readLog(L.fsRoot, job.id).includes("cancelled by the client");
            const transport = {
                ...L.transport,
                get: async (key: string) => {
                    if (key === `jobs/${job.id}/patch`) {
                        // the client cancels after `git clean`, before `git apply`: hold the runner there until
                        // its cancel watcher has seen the marker
                        fs.writeFileSync(path.join(L.fsRoot, "jobs", job.id, "cancel"), "cancelled by the test\n");
                        const until = Date.now() + 20_000;
                        while (!watcherFired() && Date.now() < until) await new Promise((r) => setTimeout(r, 25));
                    }
                    return L.transport.get(key);
                },
            };
            const rejections: unknown[] = [];
            const onRejection = (e: unknown) => rejections.push(e);
            process.on("unhandledRejection", onRejection);
            try {
                const out = await runOnce(transport, { ...L.opts, cancelPollMs: 50 });
                await new Promise((r) => setTimeout(r, 200));
                expect(out).toEqual({ state: "ran", id: job.id, exit: 125 });
            } finally {
                process.off("unhandledRejection", onRejection);
            }
            expect(rejections).toEqual([]);
            expect(readResult(L.fsRoot, job.id)).toMatchObject({ exit: 125, cancelled: true, sha: job.sha });
            expect(fs.existsSync(job.marker)).toBe(false);
            const log = readLog(L.fsRoot, job.id);
            expect(log).toContain("cancelled by the client - not starting: git apply");
            expect(log).not.toContain("[devcloud] run on");
        },
    );

    it(
        "publishes exit 125 for a running job killed by a cancel, whatever the killed process answered",
        { timeout: 120_000 },
        async () => {
            // SIGKILL leaves no exit code (read as 1) and taskkill /F reports 1: a killed job was published as
            // `exit: 1, cancelled: true` - a red suite's code (codai e2e, cloud job 20261219-093940-7b7fa3).
            const L = lane("cancel-run");
            const client = clientRepo(path.join(L.base, "client"));
            const out = path.join(L.base, "cmd-out");
            fs.mkdirSync(out, { recursive: true });
            const job = submit(L.fsRoot, client, {
                cmd: 'echo started > "$DEVCLOUD_TEST_DIR/started"; sleep 60; echo finished > "$DEVCLOUD_TEST_DIR/finished"',
                argv: [
                    "Set-Content -LiteralPath (Join-Path $env:DEVCLOUD_TEST_DIR started) -Value started; Start-Sleep -Seconds 60; Set-Content -LiteralPath (Join-Path $env:DEVCLOUD_TEST_DIR finished) -Value finished",
                ],
                env: { DEVCLOUD_TEST_DIR: out },
            });
            const run = runOnce(L.transport, { ...L.opts, cancelPollMs: 50 });
            const until = Date.now() + 60_000;
            while (!fs.existsSync(path.join(out, "started")) && Date.now() < until)
                await new Promise((r) => setTimeout(r, 25));
            expect(fs.existsSync(path.join(out, "started"))).toBe(true);
            fs.writeFileSync(path.join(L.fsRoot, "jobs", job.id, "cancel"), "cancelled by the test\n");
            const t0 = Date.now();
            expect(await run).toEqual({ state: "ran", id: job.id, exit: 125 });
            // killed, not waited for: the command would have slept for a minute
            expect(Date.now() - t0).toBeLessThan(30_000);
            expect(fs.existsSync(path.join(out, "finished"))).toBe(false);
            expect(readResult(L.fsRoot, job.id)).toMatchObject({ exit: 125, cancelled: true, sha: job.sha });
            const log = readLog(L.fsRoot, job.id);
            expect(log).toContain("cancelled by the client, killing the job");
            expect(log).toContain("[devcloud] exit 125 (cancelled by the client)");
        },
    );

    it(
        "keeps jobs/<id>/alive fresh while a job runs, removes it after the result, never writes it for a refusal",
        { timeout: 120_000 },
        async () => {
            const L = lane("alive");
            const client = clientRepo(path.join(L.base, "client"));
            const aliveKeys: string[] = [];
            const transport = {
                ...L.transport,
                put: (key: string, body: string | Uint8Array, type?: string) => {
                    if (key.endsWith("/alive")) aliveKeys.push(key);
                    return L.transport.put(key, body, type);
                },
            };
            // a refused spec is not a job anybody runs: it never says it is alive
            const refused = submit(L.fsRoot, client, { v: 3 });
            expect((await runOnce(transport, { ...L.opts, aliveSec: 1 })).exit).toBe(64);
            expect(aliveKeys).toEqual([]);
            expect(fs.existsSync(path.join(L.fsRoot, "jobs", refused.id, "alive"))).toBe(false);
            // a quiet job (no output for 3.5 s) that sleeps through more than two refresh intervals
            const job = submit(L.fsRoot, client, {
                cmd: "sleep 3.5; exit 0",
                argv: ["Start-Sleep -Milliseconds 3500; exit 0"],
            });
            const aliveFile = path.join(L.fsRoot, "jobs", job.id, "alive");
            const seen = new Set<string>();
            const bad: unknown[] = [];
            let sampling = true;
            const sampler = (async () => {
                while (sampling) {
                    try {
                        const a = JSON.parse(fs.readFileSync(aliveFile, "utf8")) as {
                            at: string;
                            host: string;
                            pid: number;
                            intervalSec: number;
                        };
                        if (
                            a.host !== L.opts.name ||
                            a.pid !== process.pid ||
                            a.intervalSec !== 1 ||
                            Number.isNaN(Date.parse(a.at))
                        )
                            bad.push(a);
                        seen.add(a.at);
                    } catch {
                        // not written yet, or already removed
                    }
                    await new Promise((r) => setTimeout(r, 50));
                }
            })();
            let out;
            try {
                out = await runOnce(transport, { ...L.opts, aliveSec: 1 });
            } finally {
                sampling = false;
                await sampler;
            }
            expect(out).toEqual({ state: "ran", id: job.id, exit: 0 });
            expect(bad).toEqual([]);
            // written when the job was accepted, then refreshed at least twice while the command slept
            expect(seen.size).toBeGreaterThanOrEqual(3);
            expect(fs.existsSync(aliveFile)).toBe(false);
            expect(readResult(L.fsRoot, job.id).exit).toBe(0);
        },
    );

    it("lets exactly one of two concurrent runners claim and run a job", { timeout: 180_000 }, async () => {
        const L = lane("race");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client);
        const both = await Promise.all([runOnce(L.transport, L.opts), runOnce(L.transport, L.opts)]);
        expect(both.map((b) => b.state).sort()).toEqual(["lost", "ran"]);
        expect(readResult(L.fsRoot, job.id).exit).toBe(7);
        expect(fs.readFileSync(job.marker, "utf8")).toBe("patched by the client\n");
    });

    it("gives a contested queue entry to exactly one of several processes", { timeout: 120_000 }, async () => {
        // A rename is NOT exclusive on Windows (8 of 8 concurrent renames of one file succeeded, 2026-12-19),
        // so the claim is an exclusive create; this pins the property across real processes on every OS.
        const L = lane("claim");
        queue(L.fsRoot, "20261219-000000-c1a1e0", JSON.stringify({ v: 2, id: "20261219-000000-c1a1e0" }));
        const go = path.join(L.base, "go");
        const code = [
            "import fs from 'node:fs';",
            "const { fsTransport } = await import(process.env.RUNNER_URL);",
            "const t = fsTransport(process.env.FS_ROOT);",
            // synchronous: an async pipe write would sit unflushed behind the spin below
            "fs.writeSync(1, 'READY\\n');",
            "const until = Date.now() + 30000;",
            "while (!fs.existsSync(process.env.GO_FILE) && Date.now() < until) {}",
            "console.log((await t.claim({ name: 'queue/20261219-000000-c1a1e0.json' })) ? 'WIN' : 'LOSE');",
        ].join("\n");
        const env = { ...process.env, RUNNER_URL: runnerUrl, FS_ROOT: L.fsRoot, GO_FILE: go };
        let ready = 0;
        const kids = Array.from({ length: 4 }, () =>
            nodeChild(["--input-type=module", "-e", code], env, (l) => {
                if (l === "READY" && ++ready === 4) fs.writeFileSync(go, "go");
            }),
        );
        const outs = await Promise.all(kids);
        const words = outs.map((o) => o.out.trim().split(/\r?\n/).pop());
        expect(outs.every((o) => o.code === 0)).toBe(true);
        expect(words.filter((w) => w === "WIN")).toHaveLength(1);
        expect(words.filter((w) => w === "LOSE")).toHaveLength(3);
        expect(fs.existsSync(path.join(L.fsRoot, "claimed", "20261219-000000-c1a1e0.json"))).toBe(true);
    });

    it("starts nothing when imported, and runs when node executes it directly", { timeout: 180_000 }, async () => {
        const L = lane("main");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client);
        const env: NodeJS.ProcessEnv = {
            ...process.env,
            DEVCLOUD_TRANSPORT: "fs",
            DEVCLOUD_FS_ROOT: L.fsRoot,
            DEVCLOUD_JOBS_DIR: L.opts.jobs,
            DEVCLOUD_TMP: L.opts.tmp,
            DEVCLOUD_HOST: "direct-host",
            RUNNER_URL: runnerUrl,
        };
        // an import (the way a test or a local executor loads it): no loop, no claim, no metadata read
        const imported = await nodeChild(
            ["--input-type=module", "-e", "await import(process.env.RUNNER_URL); console.log('IMPORTED');"],
            env,
        );
        expect(imported.code).toBe(0);
        expect(imported.out).toContain("IMPORTED");
        expect(fs.existsSync(path.join(L.fsRoot, "queue", `${job.id}.json`))).toBe(true);
        // executed directly (systemd / agent-loop.ps1 run `node runner-agent.mjs`): main() picks the fs
        // transport from the environment and, with --once, runs one pass
        const direct = await nodeChild([runnerPath, "--once"], env);
        expect(direct.code).toBe(0);
        const r = readResult(L.fsRoot, job.id);
        expect(r).toMatchObject({
            exit: 7,
            host: "direct-host",
            sha: job.sha,
            tree: job.tree,
            deltaDigest: job.digest,
        });
        expect(fs.existsSync(path.join(L.fsRoot, "queue", `${job.id}.json`))).toBe(false);
    });

    it("does not claim an entry rewritten since it was listed (the bucket's ifGenerationMatch)", async () => {
        const L = lane("generation");
        queue(L.fsRoot, "20261219-000000-9e0000", JSON.stringify({ v: 2, id: "20261219-000000-9e0000" }));
        const [listed] = await L.transport.list("queue/");
        expect(listed?.generation).toBe(sha256(JSON.stringify({ v: 2, id: "20261219-000000-9e0000" })));
        // the client marks it abandoned between the runner's list and its claim
        queue(
            L.fsRoot,
            "20261219-000000-9e0000",
            JSON.stringify({ v: 2, id: "20261219-000000-9e0000", abandonedAt: "x" }),
        );
        expect(await L.transport.claim(listed ?? { name: "" })).toBe(false);
        expect(fs.existsSync(path.join(L.fsRoot, "claimed", "20261219-000000-9e0000.json"))).toBe(false);
        // the next pass sees the marker and retires it without running anything
        expect(await runOnce(L.transport, L.opts)).toEqual({ state: "retired", id: "20261219-000000-9e0000" });
    });

    it("retires an abandoned queue entry without running or publishing anything", { timeout: 60_000 }, async () => {
        const L = lane("abandoned");
        queue(
            L.fsRoot,
            "20261219-000000-ab0000",
            JSON.stringify({ v: 2, id: "20261219-000000-ab0000", abandonedAt: "x" }),
        );
        expect(await runOnce(L.transport, L.opts)).toEqual({ state: "retired", id: "20261219-000000-ab0000" });
        expect(fs.existsSync(path.join(L.fsRoot, "jobs", "20261219-000000-ab0000", "result.json"))).toBe(false);
    });

    it("refuses an fs key that escapes the root, and maps the bucket's ws/<ws>/ prefix onto the root", async () => {
        const L = lane("escape");
        await expect(L.transport.get("../outside.txt")).rejects.toThrow(/outside/);
        await expect(L.transport.put("jobs/../../x", "y")).rejects.toThrow(/outside/);
        await L.transport.put("ws/local/heartbeat", "{}");
        expect(fs.readFileSync(path.join(L.fsRoot, "heartbeat"), "utf8")).toBe("{}");
        expect(await L.transport.get("heartbeat")).toEqual(Buffer.from("{}"));
    });
});

// F2 (2026-12-25, coordinator ba444d3f): the log is the run's evidence, and its last line is the runner's own
// `[devcloud] exit <n>`. Run 20261225-101415-437f97 (EB1, ws-codai-b2) published result.json exit 0 while the log the
// bucket kept stopped INSIDE the build-perf step: every flush fired its own PUT without waiting for the previous one,
// so an older, slower upload could land last, and a failed final upload was swallowed before the result went out
// (25 of 1711 exit-0 runs in 7 days). The transport below delays or fails log PUTs; the body is taken at call time,
// exactly as an in-flight request to the bucket carries the bytes it was sent with.
describe("runner-agent log evidence (F2)", () => {
    const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
    type FsT = ReturnType<typeof fsTransport>;
    // slowMs delays every log PUT that is not the final one; failFinal fails the final one that many times (-1 = always).
    function logTransport(inner: FsT, o: { slowMs?: number; failFinal?: number }) {
        let failsLeft = o.failFinal ?? 0;
        let finals = 0;
        const t: FsT = {
            ...inner,
            put: async (key: string, body: string | Uint8Array, type?: string) => {
                if (!key.endsWith("/log")) return inner.put(key, body, type);
                const text = typeof body === "string" ? body : Buffer.from(body).toString("utf8");
                if (/\[devcloud\] exit \d+/.test(text)) {
                    finals++;
                    if (failsLeft !== 0) {
                        if (failsLeft > 0) failsLeft--;
                        throw new Error("GCS PUT jobs/x/log -> 429 rateLimitExceeded (test)");
                    }
                    return inner.put(key, body, type);
                }
                if (o.slowMs) await sleep(o.slowMs);
                return inner.put(key, body, type);
            },
        };
        return { t, finals: () => finals };
    }
    const endsWithTrailer = (log: string, exit: number) => new RegExp(`\\[devcloud\\] exit ${exit}\\s*$`).test(log);

    it("lands the final log last: an older, slower upload never overwrites it", { timeout: 120_000 }, async () => {
        const L = lane("f2-order");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client, {
            cmd: "for i in 1 2 3 4 5 6 7 8 9 10; do echo tick $i; sleep 0.5; done; exit 7",
            argv: ['1..10 | ForEach-Object { "tick $_"; Start-Sleep -Milliseconds 500 }; exit 7'],
        });
        const lt = logTransport(L.transport, { slowMs: 6000 });
        expect(await runOnce(lt.t, L.opts)).toEqual({ state: "ran", id: job.id, exit: 7 });
        // whatever upload was still in flight lands now, as it would in the bucket
        await sleep(7000);
        const log = readLog(L.fsRoot, job.id);
        expect(log).toContain("tick 10");
        expect(endsWithTrailer(log, 7)).toBe(true);
        expect(readResult(L.fsRoot, job.id).logComplete).toBeUndefined();
    });

    it("retries a failed final log upload before it publishes the result", { timeout: 120_000 }, async () => {
        const L = lane("f2-retry");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client, { cmd: "echo done; exit 7", argv: ['"done"; exit 7'] });
        const lt = logTransport(L.transport, { failFinal: 2 });
        expect(await runOnce(lt.t, L.opts)).toEqual({ state: "ran", id: job.id, exit: 7 });
        expect(lt.finals()).toBe(3);
        expect(endsWithTrailer(readLog(L.fsRoot, job.id), 7)).toBe(true);
        expect(readResult(L.fsRoot, job.id).logComplete).toBeUndefined();
    });

    it("says so in the result when the final log upload never lands", { timeout: 120_000 }, async () => {
        const L = lane("f2-lost");
        const client = clientRepo(path.join(L.base, "client"));
        const job = submit(L.fsRoot, client, { cmd: "echo done; exit 7", argv: ['"done"; exit 7'] });
        const lt = logTransport(L.transport, { failFinal: -1 });
        expect(await runOnce(lt.t, L.opts)).toEqual({ state: "ran", id: job.id, exit: 7 });
        expect(lt.finals()).toBe(4);
        const r = readResult(L.fsRoot, job.id);
        expect(r.exit).toBe(7);
        expect(r.logComplete).toBe(false);
        expect(endsWithTrailer(readLog(L.fsRoot, job.id), 7)).toBe(false);
    });
});
