#!/usr/bin/env node
// devcloud runner-agent (DC-036): runs on a warm workspace VM, claims jobs from GCS, runs them in a
// persistent checkout (warm node_modules / turbo / pnpm store), streams the log back, suspends the VM
// when idle. Zero dependencies: GCS + Compute + Secret Manager over REST with the metadata token.
// Contract: E:\gh\agentq\spec\job.md (spec v1 and v2). Client: ps/bin/agentq-cloud.ps1.
// DC-063: the same file runs on Windows workspaces (process.platform === 'win32'): work dir C:\work,
// the command runs as a pwsh script built from spec.argv (PowerShell quoting, not POSIX), process
// trees are killed with taskkill. Linux behaviour is unchanged.
// Lane spec v2 (2026-12-19): every object goes through a TRANSPORT - `gcs` (the default, what the VMs run)
// or `fs` (DEVCLOUD_TRANSPORT=fs + DEVCLOUD_FS_ROOT=<dir>: a local / BYO / test executor without GCP) - and
// every result.json is bound to the job id, the exact sha, the sha256 of the delta and the resulting tree.
// Importing this module runs NOTHING (no metadata read, no loop): main() starts only when node executes
// this file directly, which is how systemd (Linux) and agent-loop.ps1 (Windows) start it.
import { spawn, execFile, execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { fileURLToPath } from "node:url";
// A spec the client retired before any runner claimed it (2026-12-03); see the module for why marking
// replaced this runner's habit of simply never seeing it.
import { isAbandonedSpec, isCancelledJob } from "./spec-marker.mjs";

const MD = "http://metadata.google.internal/computeMetadata/v1";
const isWin = process.platform === "win32";
// Azure nodes (2026-12-24, azure-estate.ps1 / az-provision.ps1): no GCE metadata server. cloud-init writes one
// file per attribute into ATTR_DIR (the same keys the GCE metadata carries), and the provider is the file
// `devcloud-provider` there. Ephemeral by design: such a node DELETES its own resource group when idle.
const ATTR_DIR = process.env.DEVCLOUD_ATTR_DIR || "/etc/devcloud/attrs";
const IMDS = "http://169.254.169.254/metadata";
function fileAttr(k) {
    try {
        return fs.readFileSync(path.join(ATTR_DIR, k), "utf8").trim();
    } catch {
        return null;
    }
}
const PROVIDER = (fileAttr("devcloud-provider") || "gce").toLowerCase();
// Every request has a deadline (DC-063): on ws-vitals-win a request in flight across a suspend never settled
// (heartbeat frozen at the pre-suspend time, VM RUNNING, queue never claimed). Uploads get longer.
const T = (ms) => AbortSignal.timeout(ms);
const md = async (p) =>
    (await fetch(`${MD}/${p}`, { headers: { "Metadata-Flavor": "Google" }, signal: T(15_000) })).text();
const attr = async (k, d = "") => {
    // A file attribute wins on every provider (an Azure node has only those; on GCE the dir does not exist).
    const f = fileAttr(k);
    if (f !== null) return f;
    if (PROVIDER !== "gce") return d;
    try {
        const r = await fetch(`${MD}/instance/attributes/${k}`, {
            headers: { "Metadata-Flavor": "Google" },
            signal: T(15_000),
        });
        return r.ok ? (await r.text()).trim() : d;
    } catch {
        return d;
    }
};

// The body of the Security Token Service exchange that turns an Azure managed-identity token into a GCP
// federated token (workload identity pool `audience`). Pure (the suite checks it).
export function stsExchangeBody(audience, subjectToken) {
    return {
        audience,
        grantType: "urn:ietf:params:oauth:grant-type:token-exchange",
        requestedTokenType: "urn:ietf:params:oauth:token-type:access_token",
        scope: "https://www.googleapis.com/auth/cloud-platform",
        subjectTokenType: "urn:ietf:params:oauth:token-type:jwt",
        subjectToken,
    };
}
// IMDS managed-identity token URL for one resource, for the node's user-assigned identity. Pure.
export function imdsTokenUrl(resource, clientId) {
    const q = new URLSearchParams({ "api-version": "2018-02-01", resource });
    if (clientId) q.set("client_id", clientId);
    return `${IMDS}/identity/oauth2/token?${q}`;
}
async function azureToken(resource) {
    const r = await fetch(imdsTokenUrl(resource, fileAttr("devcloud-azure-client-id") || ""), {
        headers: { Metadata: "true" },
        signal: T(15_000),
    });
    if (!r.ok) throw new Error(`IMDS token ${resource} -> ${r.status} ${(await r.text()).slice(0, 200)}`);
    return (await r.json()).access_token;
}
// Azure -> GCP, keyless: managed-identity token (audience = the codwen-devcloud app) -> STS federated token
// -> a short-lived token of the devcloud service account (it holds the bucket + secret grants).
async function gcpTokenViaFederation() {
    const subject = await azureToken(fileAttr("devcloud-azure-resource") || "");
    const s = await fetch("https://sts.googleapis.com/v1/token", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(stsExchangeBody(fileAttr("devcloud-gcp-audience") || "", subject)),
        signal: T(30_000),
    });
    if (!s.ok) throw new Error(`STS exchange -> ${s.status} ${(await s.text()).slice(0, 300)}`);
    const fed = (await s.json()).access_token;
    const sa = fileAttr("devcloud-gcp-sa") || "";
    const g = await fetch(
        `https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/${sa}:generateAccessToken`,
        {
            method: "POST",
            headers: { Authorization: `Bearer ${fed}`, "Content-Type": "application/json" },
            body: JSON.stringify({ scope: ["https://www.googleapis.com/auth/cloud-platform"], lifetime: "3600s" }),
            signal: T(30_000),
        },
    );
    if (!g.ok) throw new Error(`generateAccessToken ${sa} -> ${g.status} ${(await g.text()).slice(0, 300)}`);
    const j = await g.json();
    return { v: j.accessToken, exp: Date.parse(j.expireTime) || Date.now() + 50 * 60_000 };
}

let tok = { v: "", exp: 0 };
async function token() {
    if (Date.now() < tok.exp - 60_000) return tok.v;
    if (PROVIDER === "azure") {
        tok = await gcpTokenViaFederation();
        return tok.v;
    }
    const j = JSON.parse(await md("instance/service-accounts/default/token"));
    tok = { v: j.access_token, exp: Date.now() + j.expires_in * 1000 };
    return tok.v;
}
async function api(url, init = {}) {
    const r = await fetch(url, {
        signal: T(init.body ? 600_000 : 60_000),
        ...init,
        headers: { Authorization: `Bearer ${await token()}`, ...(init.headers || {}) },
    });
    if (!r.ok && r.status !== 404)
        throw new Error(
            `${init.method || "GET"} ${url.split("?")[0]} -> ${r.status} ${(await r.text()).slice(0, 300)}`,
        );
    return r;
}
const enc = encodeURIComponent;
const gs = {
    list: async (b, prefix) =>
        (
            await (
                await api(
                    `https://storage.googleapis.com/storage/v1/b/${b}/o?prefix=${enc(prefix)}&fields=items(name,generation)`,
                )
            ).json()
        ).items || [],
    get: async (b, o) => {
        const r = await api(`https://storage.googleapis.com/storage/v1/b/${b}/o/${enc(o)}?alt=media`);
        return r.status === 404 ? null : Buffer.from(await r.arrayBuffer());
    },
    put: async (b, o, body, type = "application/octet-stream") =>
        api(`https://storage.googleapis.com/upload/storage/v1/b/${b}/o?uploadType=media&name=${enc(o)}`, {
            method: "POST",
            body,
            headers: { "Content-Type": type },
        }),
    // plain delete (404 is fine - `api` tolerates it): used to clear ws/<ws>/busy when a job ends.
    del: async (b, o) => api(`https://storage.googleapis.com/storage/v1/b/${b}/o/${enc(o)}`, { method: "DELETE" }),
    // claim = delete with ifGenerationMatch: only one agent wins a queued job.
    claim: async (b, o, gen) => {
        const r = await fetch(`https://storage.googleapis.com/storage/v1/b/${b}/o/${enc(o)}?ifGenerationMatch=${gen}`, {
            method: "DELETE",
            headers: { Authorization: `Bearer ${await token()}` },
            signal: T(60_000),
        });
        return r.status === 204;
    },
    // create-only upload (2026-12-19): ifGenerationMatch=0 succeeds only while NO live object exists, so a
    // second writer - a duplicate run, a runner that comes back late from a partition - can never replace
    // a result that is already published. false = it already exists (412).
    create: async (b, o, body, type = "application/octet-stream") => {
        const r = await fetch(
            `https://storage.googleapis.com/upload/storage/v1/b/${b}/o?uploadType=media&ifGenerationMatch=0&name=${enc(o)}`,
            {
                method: "POST",
                body,
                headers: { Authorization: `Bearer ${await token()}`, "Content-Type": type },
                signal: T(600_000),
            },
        );
        if (r.status === 412) return false;
        if (!r.ok) throw new Error(`POST ${o} (create-only) -> ${r.status} ${(await r.text()).slice(0, 300)}`);
        return true;
    },
};

// The transport every object goes through; keys are the bucket's object names. GCS keeps today's
// semantics exactly - only the bucket is bound here.
function gcsTransport(bucket) {
    return {
        kind: "gcs",
        list: (prefix) => gs.list(bucket, prefix),
        get: (key) => gs.get(bucket, key),
        put: (key, body, type) => gs.put(bucket, key, body, type),
        del: (key) => gs.del(bucket, key),
        claim: (item) => gs.claim(bucket, item.name, item.generation),
        create: (key, body, type) => gs.create(bucket, key, body, type),
    };
}

/**
 * Filesystem transport (lane spec v2): the bucket's objects as files under ONE root, for a local, BYO or
 * test executor that has no GCP at all. One root is one workspace, so a `ws/<ws>/` key prefix is dropped:
 *   queue/<id>.json      the spec; a client writes it LAST, under a dot-name, then renames it in
 *   claimed/<id>.json    the claim: an EXCLUSIVE create ('wx') of this copy, then the queue entry is removed
 *   jobs/<id>/...        bundle, patch, cancel (client); claimed, log, result.json (runner)
 *   heartbeat, busy, nodes/<host>.json, repos/<repo>.json - runner state, as on the bucket
 * Why not a rename: it is not exclusive on Windows - measured 2026-12-19 (node 26, NTFS), 8 of 8 processes
 * renaming the same queue file at once ALL succeeded, while 'wx' gave exactly one winner every round.
 * `generation` is the sha256 of the entry as listed, and a claim fails when the entry changed since (the
 * bucket's ifGenerationMatch), so a spec rewritten in between - a client marking it abandoned - is re-read
 * on the next tick instead of run from a stale copy. result.json is create-only ('wx') too: a second writer
 * gets EEXIST and replaces nothing. Every other write is a dot-named temp file + rename (last writer wins,
 * as on the bucket), so a reader never sees half an object. A key outside the root is refused.
 * @param {string} root
 */
export function fsTransport(root) {
    const base = path.resolve(root);
    const rel = (key) => String(key).replace(/^ws\/[^/]+\//, "");
    const abs = (key) => {
        const p = path.resolve(base, ...rel(key).split("/").filter(Boolean));
        const r = path.relative(base, p);
        if (!r || r === ".." || r.startsWith(`..${path.sep}`) || path.isAbsolute(r)) {
            throw new Error(`fs transport: key ${JSON.stringify(key)} is outside ${base}`);
        }
        return p;
    };
    const gone = (e) => e.code === "ENOENT" || e.code === "ENOTDIR" || e.code === "EISDIR";
    const readOrNull = (p) => {
        try {
            return fs.readFileSync(p);
        } catch (e) {
            if (gone(e)) return null;
            throw e;
        }
    };
    const replace = (p, body) => {
        fs.mkdirSync(path.dirname(p), { recursive: true });
        const tmp = path.join(path.dirname(p), `.${path.basename(p)}.${process.pid}.${crypto.randomUUID()}.tmp`);
        fs.writeFileSync(tmp, body);
        try {
            fs.renameSync(tmp, p);
        } catch (e) {
            fs.rmSync(tmp, { force: true });
            throw e;
        }
    };
    return {
        kind: "fs",
        root: base,
        list: async (prefix) => {
            let entries;
            try {
                entries = fs.readdirSync(abs(prefix), { withFileTypes: true });
            } catch (e) {
                if (e.code === "ENOENT") return [];
                throw e;
            }
            const p = rel(prefix);
            const dir = p.endsWith("/") ? p : `${p}/`;
            const items = [];
            // dot-names are writes in flight (ours or a client's): never listed, never claimed
            for (const d of entries) {
                if (!d.isFile() || d.name.startsWith(".")) continue;
                const body = readOrNull(path.join(abs(prefix), d.name));
                if (body) items.push({ name: dir + d.name, generation: sha256hex(body) });
            }
            return items;
        },
        get: async (key) => readOrNull(abs(key)),
        put: async (key, body) => replace(abs(key), body),
        del: async (key) => fs.rmSync(abs(key), { force: true }),
        claim: async (item) => {
            const src = abs(item.name);
            const dst = abs(`claimed/${path.basename(src)}`);
            const body = readOrNull(src);
            if (!body) return false; // another runner took it first
            if (item.generation !== undefined && sha256hex(body) !== item.generation) return false;
            fs.mkdirSync(path.dirname(dst), { recursive: true });
            try {
                fs.writeFileSync(dst, body, { flag: "wx" });
            } catch (e) {
                if (e.code !== "EEXIST") throw e;
                // Someone else owns it. A queue entry identical to its claimed copy is a leftover of that
                // claim (its owner died between the two steps, or could not remove it): clear it so it
                // is not listed forever. Nothing is run either way.
                const owned = readOrNull(dst);
                if (owned && owned.equals(body)) fs.rmSync(src, { force: true });
                return false;
            }
            try {
                fs.rmSync(src, { force: true });
            } catch (e) {
                log("claim: queue entry not removed (a later claimer clears it)", item.name, e.message);
            }
            return true;
        },
        create: async (key, body) => {
            const p = abs(key);
            fs.mkdirSync(path.dirname(p), { recursive: true });
            try {
                fs.writeFileSync(p, body, { flag: "wx" });
                return true;
            } catch (e) {
                if (e.code === "EEXIST") return false;
                throw e;
            }
        },
    };
}

// Configuration and transport, filled by configure() - LAZILY (2026-12-19): importing this module (a test,
// a local executor) must not touch the GCE metadata server or start anything. GCS mode reads exactly the
// metadata keys it always read; FS mode reads the environment (fsConfig).
let cfg = null;
let store = null;
function configure(transport, c) {
    store = transport;
    cfg = c;
}
async function gcsConfig() {
    const c = {
        bucket: await attr("devcloud-bucket"),
        ws: await attr("devcloud-ws"),
        idleMin: Number(await attr("devcloud-idle-min", "15")),
        // devbox: interactive workspace (VS Code Remote / SSH / codaid). Never suspend while a session or load is present.
        interactive: (await attr("devcloud-interactive", "0")) === "1",
        busyLoad: Number(await attr("devcloud-busy-load", "1.0")),
        // GCE reads these from the metadata server; an Azure node carries them as file attributes (project =
        // the subscription, zone = the region, name = the VM, plus the resource group it deletes when idle).
        project: PROVIDER === "azure" ? await attr("devcloud-azure-subscription") : await md("project/project-id"),
        zone: PROVIDER === "azure" ? await attr("devcloud-azure-region") : (await md("instance/zone")).split("/").pop(),
        name: PROVIDER === "azure" ? await attr("devcloud-vm-name") : await md("instance/name"),
        provider: PROVIDER,
        resourceGroup: PROVIDER === "azure" ? await attr("devcloud-azure-rg") : "",
        // the control plane (bucket, secret, turbo cache) may live in another project than the VM
        secretProject: await attr("devcloud-secret-project", ""),
        turboSecret: await attr("devcloud-turbo-secret", "devcloud-turbo-token"),
        turboApi: await attr("devcloud-turbo-api", ""),
        work: isWin ? await attr("devcloud-work", "C:\\work") : "/work",
        // extra `git clean -e` patterns kept between jobs (comma list), e.g. ws-watch-faces keeps Gradle `build`
        // dirs + pinned tool jars so gates stay incremental. Default empty = only the warm caches below.
        cleanKeep: splitList(await attr("devcloud-clean-keep", "")),
        tmp: os.tmpdir(),
        cancelPollMs: 5000,
        // per-job liveness (jobs/<id>/alive) refresh, seconds; optional metadata, default 10
        aliveSec: positiveOr(await attr("devcloud-alive-sec", "10"), 10),
    };
    if (!c.secretProject) c.secretProject = c.project;
    // Job checkouts (git checkout -f + clean -ffdx every job). On an interactive devbox /work/<repo> is the TEAM
    // repo people edit (agentq ADR 0007), so jobs get their own tree: /work/.jobs/<repo>. Runners keep /work/<repo>.
    c.jobs = await attr("devcloud-jobs-dir", c.interactive ? path.join(c.work, ".jobs") : c.work);
    return c;
}
// FS mode: everything under the transport root unless the environment (or a caller of runOnce) says
// otherwise. Never suspends (idleMin 0 - there is no VM), reads no secret, no metadata.
function fsConfig(transport, opts = {}) {
    const env = process.env;
    const work = path.resolve(opts.work ?? env.DEVCLOUD_WORK ?? path.join(transport.root ?? os.tmpdir(), "work"));
    return {
        bucket: "",
        ws: opts.ws ?? env.DEVCLOUD_WS ?? "local",
        idleMin: 0,
        interactive: false,
        busyLoad: 1,
        project: "",
        zone: "",
        name: opts.name ?? env.DEVCLOUD_HOST ?? os.hostname(),
        secretProject: "",
        turboSecret: "",
        turboApi: "",
        work,
        cleanKeep: opts.cleanKeep ?? splitList(env.DEVCLOUD_CLEAN_KEEP ?? ""),
        jobs: path.resolve(opts.jobs ?? env.DEVCLOUD_JOBS_DIR ?? work),
        tmp: path.resolve(opts.tmp ?? env.DEVCLOUD_TMP ?? os.tmpdir()),
        cancelPollMs: positiveOr(opts.cancelPollMs, 5000),
        aliveSec: positiveOr(opts.aliveSec ?? env.DEVCLOUD_ALIVE_SEC, 10),
    };
}
// A positive finite number, else the default: a typo in an env var or a metadata attribute must not turn a
// timer into a busy loop (0, NaN) or switch it off.
function positiveOr(v, dflt) {
    const n = Number(v);
    return Number.isFinite(n) && n > 0 ? n : dflt;
}
function splitList(s) {
    return String(s)
        .split(",")
        .map((x) => x.trim())
        .filter(Boolean);
}
// Spec versions this runner executes (spec/job.md "Versioning"). Anything else - a newer client, a corrupted
// or hand-written entry - gets a result with exit 64 and is NEVER run: an unknown version may carry a field
// whose meaning this runner does not know, and guessing would run the wrong work.
export const SPEC_VERSIONS = Object.freeze([1, 2]);
// The warm caches `git clean` keeps between jobs (+ metadata devcloud-clean-keep). ONE list, read by the clean
// AND by the tree attestation, so what the clean keeps can never be mistaken for the job's own tree.
const WARM_KEEP = ["node_modules", ".turbo", "target", ".gradle", ".pnpm-store"];
const sha256hex = (buf) =>
    crypto
        .createHash("sha256")
        .update(buf ?? Buffer.alloc(0))
        .digest("hex");
const log = (...a) => console.log(new Date().toISOString(), ...a);
let turboToken = "";
async function loadTurbo() {
    if (!cfg.turboApi) return;
    try {
        const r = await api(
            `https://secretmanager.googleapis.com/v1/projects/${cfg.secretProject}/secrets/${cfg.turboSecret}/versions/latest:access`,
        );
        turboToken = Buffer.from((await r.json()).payload.data, "base64")
            .toString("utf8")
            .trim();
    } catch (e) {
        log("turbo token unavailable:", e.message);
    }
}

function sh(cmd, args, opts = {}) {
    return execFileSync(cmd, args, { stdio: ["ignore", "pipe", "pipe"], maxBuffer: 1 << 28, ...opts }).toString();
}
const repoKey = (r) =>
    String(r)
        .toLowerCase()
        .replace(/[^\w.-]/g, "_");

// Windows: the client sends argv (spec.argv) besides the POSIX-quoted cmd. One element = a pwsh
// script line as-is (`-- 'pnpm typecheck; cargo test'`); several = a command invocation, each token
// single-quoted for PowerShell. The script ends with the native exit code: `pwsh -Command` alone
// maps any native failure to 1 (measured: `cmd /c exit 5` -> 1), which would hide real codes.
const psq = (s) => (/^[\w@./:=,+\\-]+$/.test(s) ? s : `'${String(s).replace(/'/g, "''")}'`);
function winScript(spec) {
    const argv = Array.isArray(spec.argv) && spec.argv.length ? spec.argv.map(String) : null;
    const body = !argv ? spec.cmd : argv.length === 1 ? argv[0] : `& ${argv.map(psq).join(" ")}`;
    return [
        "$ErrorActionPreference = 'Continue'",
        "$global:LASTEXITCODE = 0",
        body,
        "$devcloudOk = $?",
        "if ($LASTEXITCODE) { exit $LASTEXITCODE }",
        "if (-not $devcloudOk) { exit 1 }",
        "exit 0",
        "",
    ].join("\r\n");
}
// Nothing to kill when a cancel lands BETWEEN two steps: no child is running then. That used to throw on
// `p.pid` inside the cancel watcher - an unhandled rejection that took the whole agent down mid-job, with
// no result published (2026-12-19). The watcher also stops the NEXT step from starting (see step()).
function killTree(p) {
    if (!p) return;
    if (isWin) {
        try {
            execFileSync("taskkill", ["/T", "/F", "/PID", String(p.pid)], { stdio: "ignore" });
        } catch {
            p.kill();
        }
        return;
    }
    try {
        process.kill(-p.pid, "SIGKILL");
    } catch {
        p.kill("SIGKILL");
    }
}
// What a step() started after a cancel rejects with: the job ends with exit 125 and nothing new runs.
class CancelledError extends Error {}

// Free disk on the work volume, GB, or null when unreadable (never 0: "not measured" and "full" are
// different facts - the autoscaler treats null as unknown, the disk alarm needs a real number).
// Published in every heartbeat (2026-12-17) after an ENOSPC on ws-codai failed land gates with only
// the tool's out-of-space error to explain them.
function freeGB() {
    try {
        const st = fs.statfsSync(cfg.work);
        return Math.round(((st.bavail * st.bsize) / 1e9) * 10) / 10;
    } catch {
        return null;
    }
}

// Both child streams are piped (stdio: ["ignore", "pipe", "pipe"]) and appended to the SAME
// jobs/<id>/log, so a suite's stderr used to be indistinguishable from its stdout - a failure whose
// only evidence was on stderr read as "the process printed nothing". Tag every stderr LINE with a
// prefix so the two streams can be told apart in the log. Chunk boundaries are unrelated to line
// boundaries, so a line split across two chunks can carry the tag twice; that is cosmetic, never
// lossy. The per-chunk append+flush below is unchanged.
const tagStderr = (s) => s.replace(/^(?=[^\r\n])/gm, "[devcloud:stderr] ");

// Shas this workspace has (and therefore all their ancestors): the client picks its bundle base from
// these via merge-base, so only the commits the workspace lacks travel.
async function publishKnown(repo, dir, sha) {
    const f = path.join(cfg.jobs, `.known-${repo}.json`);
    let shas = [];
    try {
        shas = JSON.parse(fs.readFileSync(f, "utf8")).shas || [];
    } catch {}
    shas = [sha, ...shas.filter((s) => s !== sha)].slice(0, 30);
    shas = shas.filter((s) => {
        try {
            sh("git", ["-C", dir, "cat-file", "-e", `${s}^{commit}`]);
            return true;
        } catch {
            return false;
        }
    });
    const doc = JSON.stringify({ repo, shas, at: new Date().toISOString(), host: cfg.name });
    fs.writeFileSync(f, doc);
    // Keep the checkout's incoming refs bounded (2026-12-17): every job fetches to
    // refs/devcloud/in/<jobId> and nothing ever deleted them - MEASURED on ws-codai: 5,513 packs /
    // 13 GB of .git, with gc.auto=0 so nothing collapses them. The known list keeps 30 shas, so the
    // 30 newest refs are all that can ever resolve; older refs only force every gc to scan objects no
    // reader can ask for. Deleting them is safe by this function's own contract: a sha dropped from
    // both the refs and the known list is simply re-sent by the client's next thin bundle.
    try {
        const refs = sh("git", [
            "-C",
            dir,
            "for-each-ref",
            "--sort=-creatordate",
            "--format=%(refname)",
            "refs/devcloud/in",
        ])
            .trim()
            .split("\n")
            .filter(Boolean);
        for (const r of refs.slice(30)) sh("git", ["-C", dir, "update-ref", "-d", r]);
    } catch (e) {
        log("ref prune", e.message);
    }
    await store.put(`ws/${cfg.ws}/repos/${repo}.json`, doc, "application/json").catch((e) => log("known", e.message));
}

// The bundle-base claim the client reads (ws/<ws>/repos/<repo>.json) is a CACHE of what this disk
// already has, never data. A VM that was recreated, rebaked or reset keeps a job checkout with fewer
// commits than the claim still names, so the client picks an unusable base and dies with "Repository
// lacks these prerequisite commits" -- and re-sends the same thin bundle on every retry. workspace.ps1
// clears the claim only on the instance-create path, so every other way a disk is lost leaves it stale.
// Drop the shas this disk cannot prove, in place, keeping the newest-first order. A shorter or empty
// claim can only ever make the client ship a BIGGER bundle, so this repair can never turn a working job
// into a failing one; a healthy workspace changes nothing and writes nothing.
async function healKnownClaims() {
    let items;
    try {
        items = await store.list(`ws/${cfg.ws}/repos/`);
    } catch (e) {
        log("heal list", e.message);
        return;
    }
    for (const it of items) {
        if (!it.name.endsWith(".json")) continue;
        const repo = it.name.slice(it.name.lastIndexOf("/") + 1).replace(/\.json$/, "");
        try {
            const raw = await store.get(it.name);
            if (!raw) continue;
            const doc = JSON.parse(raw.toString());
            const shas = Array.isArray(doc.shas) ? doc.shas : [];
            const dir = path.join(cfg.jobs, repo);
            // A missing checkout dir, or one that is not a git repository, proves no sha: cat-file
            // throws for each and the list collapses to [] (an empty claim = a full bundle).
            const present = shas.filter((s) => {
                try {
                    sh("git", ["-C", dir, "cat-file", "-e", `${s}^{commit}`]);
                    return true;
                } catch {
                    return false;
                }
            });
            if (present.length === shas.length) continue; // healthy: zero writes
            await store.put(
                it.name,
                JSON.stringify({ repo, shas: present, at: new Date().toISOString(), host: cfg.name }),
                "application/json",
            );
            log("heal", repo, `${shas.length} -> ${present.length} shas`);
        } catch (e) {
            log("heal", repo, e.message);
        }
    }
}

// The workspace advertises WHICH job it is running, for the WHOLE duration of that job, on
// ws/<ws>/busy. A client that is about to reset a wedged workspace reads it first, so it never reboots
// the VM out from under a peer's run - the old client only asked whether ITS OWN job had been claimed,
// so a reset killed a peer build (ws-codai, 2026-11-26). A marker that has outlived its deadline is a
// wedge, not a live peer, and a client may then reset it - so the deadline is BOUNDED and REFRESHED
// while the job really runs (2026-11-28). It used to be `at + the job's own timeoutSec` (up to 90 min):
// a job killed together with its VM then left a marker that made every peer-aware heal answer
// `skip-peer` for that whole window, and the land that resumed ws-agentq sat unclaimed 105 min behind
// it (pre-gate job 20261128-133944-8f1895). The bound must stay well above the refresh interval.
const BUSY_TTL_SEC = 300;
async function markBusy(spec) {
    const timeoutSec = Number(spec.timeoutSec) || 3600;
    const ttlSec = Math.min(timeoutSec, BUSY_TTL_SEC);
    await store
        .put(
            `ws/${cfg.ws}/busy`,
            JSON.stringify({
                job: spec.id,
                host: cfg.name,
                at: new Date().toISOString(),
                timeoutSec,
                ttlSec,
                until: new Date(Date.now() + ttlSec * 1000).toISOString(),
            }),
            "application/json",
        )
        .catch((e) => log("busy marker", e.message));
}
async function clearBusy(jobId) {
    // Only clear the marker if it is OURS: never erase a peer's claim to this workspace.
    try {
        const raw = await store.get(`ws/${cfg.ws}/busy`);
        if (!raw) return;
        if (JSON.parse(raw.toString()).job !== jobId) return;
        await store.del(`ws/${cfg.ws}/busy`);
    } catch (e) {
        log("busy clear", e.message);
    }
}

// A marker whose host is THIS workspace is ours by construction (one workspace = one VM) and at startup
// this process holds no job, so whatever is there is a leftover from a killed or restarted agent. Left
// alone it makes every peer-aware heal answer `skip-peer` until its TTL expires, which is exactly how a
// frozen runner kept a land waiting (2026-11-28). Cheap: one GET, and only a DEL when it is ours.
async function clearStaleBusyOnStart() {
    try {
        const raw = await store.get(`ws/${cfg.ws}/busy`);
        if (!raw) return;
        const m = JSON.parse(raw.toString());
        if (m.host !== cfg.name) return;
        await store.del(`ws/${cfg.ws}/busy`);
        log("cleared the previous agent's busy marker", m.job);
    } catch (e) {
        log("busy clear on start", e.message);
    }
}

// Per-JOB liveness (2026-12-19): `jobs/<id>/alive` = {at, host, pid, intervalSec}, written once the spec is
// accepted and then every cfg.aliveSec (= intervalSec, so a reader needs no configuration to apply its
// staleness rule) until result.json is published, then deleted (best effort). The log is flushed only
// on output, `nodes/<host>.json` is not refreshed during a job and `busy` is one shared last-writer-wins key,
// so without it a client cannot tell a dead or frozen runner from a quiet long job. Never fatal: a failed
// write is logged. Writes are chained, so the delete cannot be overtaken by a write still in flight. A job
// that ends WITHOUT a result (the publish itself failed) keeps its last `alive`: it goes stale, which is
// exactly what tells the client that nothing is running it any more. Module state: one job per process.
let alive = null;
function startAlive(id) {
    const a = { key: `jobs/${id}/alive`, chain: Promise.resolve(), timer: null };
    const write = () => {
        a.chain = a.chain.then(() =>
            store
                .put(
                    a.key,
                    JSON.stringify({
                        at: new Date().toISOString(),
                        host: cfg.name,
                        pid: process.pid,
                        intervalSec: cfg.aliveSec,
                    }),
                    "application/json",
                )
                .catch((e) => log("alive", id, e.message)),
        );
        return a.chain;
    };
    alive = a;
    a.timer = setInterval(() => void write(), cfg.aliveSec * 1000);
    a.timer.unref();
    return write();
}
async function stopAlive(remove) {
    const a = alive;
    if (!a) return;
    alive = null;
    clearInterval(a.timer);
    await a.chain;
    if (remove) await store.del(a.key).catch((e) => log("alive delete", a.key, e.message));
}

// A throwaway git view of the checkout (lane spec v2): an index holding <sha> (+ the delta, staged with
// `apply --cached`) and an object dir that borrows the checkout's as an alternate - so neither the
// checkout's own index nor its object store is ever written (gc.auto=0 there: nothing may pile up). The
// index starts as a copy of the real one, whose stat cache means `add -u` later re-hashes only the files the
// delta touched; its mtime is kept so git's racy-entry check stays as strict as on the original.
// Asynchronous on purpose: a large checkout must not freeze the loop that refreshes the busy marker and
// watches for a cancel. Returns the `git` runner bound to that view.
async function stageTree(dir, scratch, sha, patchFile) {
    const ix = path.join(scratch, "attest.index");
    const objects = path.join(scratch, "attest-objects");
    fs.mkdirSync(objects, { recursive: true });
    const env = {
        ...process.env,
        GIT_INDEX_FILE: ix,
        GIT_OBJECT_DIRECTORY: objects,
        GIT_ALTERNATE_OBJECT_DIRECTORIES: path.join(dir, ".git", "objects"),
    };
    const git = (args) =>
        new Promise((resolve, reject) =>
            execFile(
                "git",
                ["-C", dir, ...args],
                { env, timeout: 300_000, maxBuffer: 1 << 28, windowsHide: true },
                (err, stdout, stderr) =>
                    err
                        ? reject(new Error(`git ${args[0]}: ${String(stderr || err.message).trim()}`))
                        : resolve(stdout),
            ),
        );
    const real = path.join(dir, ".git", "index");
    try {
        if (!fs.existsSync(real)) throw new Error("no index to seed from");
        fs.copyFileSync(real, ix);
        const st = fs.statSync(real);
        fs.utimesSync(ix, st.atime, st.mtime);
        await git(["read-tree", "--reset", sha]);
    } catch {
        // an index git cannot reuse here only costs speed: start from the tree, re-hash everything
        fs.rmSync(ix, { force: true });
        await git(["read-tree", sha]);
    }
    if (patchFile) await git(["apply", "--cached", "--binary", "--whitespace=nowarn", patchFile]);
    return git;
}

// The paths the staged delta ADDS (absent from <sha>; a rename's target included).
async function addedPaths(git, sha) {
    return (await git(["diff-index", "--cached", "--name-only", "--no-renames", "--diff-filter=A", "-z", sha]))
        .split("\0")
        .filter(Boolean);
}

// A path the delta ADDS can already sit on the disk: `git clean` keeps everything under the warm-cache paths
// (target/, node_modules/, metadata devcloud-clean-keep ...), so a PREVIOUS job's copy of a delta-added file
// survives there, and `git apply` then refuses the whole delta with "already exists in working directory" -
// the lane failed every such job until someone wiped the workspace (2026-12-19). Remove exactly those files
// and nothing else of the cache. They are untracked by construction (the path is not in <sha>, and the
// checkout is <sha>); only an exact-name hit counts, because on a case-insensitive disk a differently-cased
// hit is another, possibly tracked, path. A directory where the delta wants a file is left to git apply, and
// so is a path reached through a symbolic link or junction: that file may live outside the checkout.
function clearAddedLeftovers(dir, added) {
    const cleared = [];
    const linked = (parts) => {
        for (let i = 1; i < parts.length; i++) {
            try {
                if (fs.lstatSync(path.join(dir, ...parts.slice(0, i))).isSymbolicLink()) return true;
            } catch {
                return true;
            }
        }
        return false;
    };
    for (const rel of added) {
        const parts = rel.split("/");
        const p = path.join(dir, ...parts);
        let st = null;
        try {
            st = fs.lstatSync(p);
        } catch {
            continue;
        }
        if (st.isDirectory() || linked(parts) || !fs.readdirSync(path.dirname(p)).includes(path.basename(p))) continue;
        fs.rmSync(p, { force: true });
        cleared.push(rel);
    }
    return cleared;
}

// The tree the command will see, as a git tree id: `add -u` records on the staged view what is really on
// the disk, then write-tree. The warm caches never enter it: they are untracked and `add -u` never adds an
// untracked path, so even a repo that does not gitignore node_modules or target/ attests the client's tree;
// a file the delta ADDS counts even under a kept path, because the staged view already tracks it.
// `untracked` = what `git clean` should have removed and did not, with the SAME -e list
// (`ls-files -x` = `clean -x -e`): files the command would see that the client never sent.
async function attestTree(git, keep) {
    await git(["add", "-u"]);
    const untracked = (await git(["ls-files", "-z", "--others", ...keep.flatMap((k) => ["-x", k])]))
        .split("\0")
        .filter(Boolean);
    return { tree: (await git(["write-tree"])).trim(), untracked };
}

// A claimed queue entry that is not a JSON object still gets a RESULT (refused as an unreadable spec,
// exit 64): the claim already took it off the queue, so throwing here used to take the whole agent down and
// leave the client waiting for a result that could never come. A spec without an id falls back to the
// queue entry's own name, which is the id the client polls.
function parseSpec(raw, qid) {
    try {
        const spec = JSON.parse(raw.toString());
        if (spec && typeof spec === "object" && !Array.isArray(spec)) {
            if (typeof spec.id !== "string" || !spec.id) spec.id = qid;
            return spec;
        }
    } catch {
        // fall through: refused below with its queue name as the id
    }
    return { id: qid, unreadable: true };
}

async function runJob(spec) {
    const t0 = Date.now();
    const phases = {};
    const repo = repoKey(spec.repo);
    const dir = path.join(cfg.jobs, repo);
    const out = [];
    let dirty = true;
    let lastFlush = 0;
    // What THIS result is bound to (lane spec v2): filled as the sync step learns it, null until then.
    const attest = { sha: null, deltaDigest: null, tree: null };
    // Set when the runner refuses to run the command (exit 65): `reason` and the `mismatch` details.
    let refusal = null;
    // The child of the step currently running, so the cancel watcher below can kill it. Kept at runJob
    // scope because `step` is defined here and one job runs at most one child at a time.
    let currentChild = null;
    // Set by the cancel watcher. A cancel can land while no child runs (between two steps): then there is
    // nothing to kill, and step() refuses to start the next one, so the job still ends with 125.
    let cancelled = false;
    const append = (s) => {
        out.push(s);
        dirty = true;
    };
    // F2 (2026-12-25, coordinator ba444d3f): the log is the run's EVIDENCE, one object that every flush overwrites.
    // The flushes used to fire their PUTs without waiting for each other, so an older, slower upload could land after
    // a newer one: run 20261225-101415-437f97 published result.json exit 0 while the log the bucket kept stopped
    // INSIDE build-perf (25 of 1711 exit-0 runs in 7 days). Now every upload runs on one chain, at most one waits
    // behind the one in flight, and each takes the log as it is when it STARTS - a later upload carries at least
    // what an earlier one did, so an older one can never land last.
    let logChain = Promise.resolve();
    let logQueued = false;
    const putLog = (body) => store.put(`jobs/${spec.id}/log`, body, "text/plain; charset=utf-8");
    const flush = (force = false) => {
        if (!dirty || (!force && Date.now() - lastFlush < 2000)) return logChain;
        lastFlush = Date.now();
        if (logQueued) return logChain;
        logQueued = true;
        logChain = logChain.then(async () => {
            logQueued = false;
            dirty = false;
            await putLog(out.join("")).catch((e) => log("log flush", e.message));
        });
        return logChain;
    };
    // The LAST upload - the one carrying the runner's own `[devcloud] exit <n>` - goes after every earlier one has
    // landed, and is retried: the bucket takes one write per second per object, and a failure here used to be
    // swallowed while the result was published anyway. Returns whether it landed; if not, the result says
    // `logComplete: false`, so no reader takes the exit code for a proven verdict.
    const finalFlush = async () => {
        await logChain;
        for (let attempt = 1; attempt <= 4; attempt++) {
            if (attempt > 1) await new Promise((r) => setTimeout(r, 1100 * 2 ** (attempt - 2)));
            dirty = false;
            try {
                await putLog(out.join(""));
                return true;
            } catch (e) {
                log("final log flush", `attempt ${attempt} of 4:`, e.message);
            }
        }
        return false;
    };
    const step = (cmd, args, o = {}) => {
        if (cancelled) {
            append(`[devcloud] cancelled by the client - not starting: ${cmd} ${args.join(" ")}\n`);
            return Promise.reject(new CancelledError(`${cmd} ${args[0] ?? ""}`.trim()));
        }
        return new Promise((res) => {
            append(`$ ${cmd} ${args.join(" ")}\n`);
            const p = spawn(cmd, args, {
                cwd: o.cwd || dir,
                env: o.env || process.env,
                stdio: ["ignore", "pipe", "pipe"],
                detached: !isWin,
                windowsHide: true,
            });
            let killed = false;
            currentChild = p;
            const timer = o.timeoutSec
                ? setTimeout(() => {
                      killed = true;
                      append(`\n[devcloud] timeout after ${o.timeoutSec}s, killing\n`);
                      killTree(p);
                  }, o.timeoutSec * 1000)
                : null;
            p.stdout.on("data", (d) => {
                append(d.toString());
                void flush();
            });
            p.stderr.on("data", (d) => {
                append(tagStderr(d.toString()));
                void flush();
            });
            // The step ends when the process ends, not when its streams close. A tool that
            // starts a daemon hands that daemon the handles it inherited from us: Gradle's
            // daemon outlives its client by hours, so `close` - process exit AND both streams
            // closed - never fires, and the job never publishes an exit code. Measured
            // 2026-11-25: the log ended with `assemble exit=0`, every process we started had
            // exited, and result.json was still absent ten minutes later; three android jobs
            // were abandoned and the instance was reset twice. The daemon holding a pipe to a
            // reader that has stopped caring is the toolchain's business, and killing the
            // daemon to make a bookkeeping event fire would trade a hang for a rebuilt JVM.
            let settled = false;
            const settle = (code) => {
                if (settled) return;
                settled = true;
                if (currentChild === p) currentChild = null;
                if (timer) clearTimeout(timer);
                res(killed ? 124 : (code ?? 1));
            };
            p.on("error", (e) => {
                append(`[devcloud] spawn ${cmd}: ${e.message}\n`);
                settle(1);
            });
            // `close` normally arrives first and stays the fast path; the exit handler is what
            // makes a step whose pipes are still held by a daemon (or by a grandchild that
            // outlives its parent) finish at all. Half a second after exit covers the output
            // still sitting in the pipe, which `close` would otherwise have delivered.
            p.on("close", (code) => settle(code));
            p.on("exit", (code) => setTimeout(() => settle(code), 500));
        });
    };
    // The result, published exactly once (2026-12-19): create-only, so a duplicate or late writer can never
    // replace a result that is already there - it is logged instead. Bound to the exact work (lane spec v2):
    // `specV` as read, `sha` checked out, `deltaDigest` = sha256 of the delta bytes applied (sha256 of empty
    // input when none), `tree` = the tree the command saw. Same fields for every spec version.
    const publish = async (exit, cancelled, extra = {}) => {
        const result = {
            v: 1,
            id: spec.id,
            exit,
            durSec: Math.round((Date.now() - t0) / 100) / 10,
            phases,
            host: cfg.name,
            vcpu: os.cpus().length,
            cancelled: cancelled || undefined,
            finishedAt: new Date().toISOString(),
            specV: spec.unreadable ? null : (spec.v ?? null),
            sha: attest.sha,
            deltaDigest: attest.deltaDigest,
            tree: attest.tree,
            ...extra,
        };
        const created = await store.create(`jobs/${spec.id}/result.json`, JSON.stringify(result), "application/json");
        // the result is what the client waits for: once it exists the job is no longer alive
        await stopAlive(true);
        if (!created) log("job", spec.id, "result.json already exists - NOT overwritten; this run's exit was", exit);
        log("job", spec.id, "exit", exit, JSON.stringify(phases));
        return exit;
    };
    await store
        .put(
            `jobs/${spec.id}/claimed`,
            JSON.stringify({ at: new Date().toISOString(), host: cfg.name }),
            "application/json",
        )
        .catch(() => {});
    // A version this runner does not know is refused BEFORE anything touches the checkout (exit 64, the
    // family the client already reads as "this runner could not execute the work").
    if (!SPEC_VERSIONS.includes(spec.v)) {
        const reason = spec.unreadable ? "unreadable spec" : "unsupported spec version";
        append(
            `[devcloud] REFUSED (${reason}): spec v=${JSON.stringify(spec.v ?? null)}, this runner runs v ${SPEC_VERSIONS.join(", ")} - nothing was run\n`,
        );
        append("\n[devcloud] exit 64\n");
        const refusedLogLanded = await finalFlush();
        return publish(64, false, { reason, ...(refusedLogLanded ? {} : { logComplete: false }) });
    }
    // Accepted: from here until its result is published, the job says it is alive (never for a refused spec).
    await startAlive(spec.id);
    // Watch for a client CANCELLATION while this job runs (2026-12-15). Queued jobs are covered by the
    // claim loop; a CLAIMED job has had its spec deleted, so the marker is the only way to stop it. Why it
    // matters, measured: `jobs.ps1 kill` stopped only the LOCAL waiter, and the abandoned run held the
    // workspace for another 25 min while the next land queued behind it on a one-runner VM. The marker is
    // polled (not pushed) because the runner has no inbound channel; 5 s is far below any suite's cost.
    // Disk truth in the job's own log (2026-12-17): the land that failed on ENOSPC showed only the
    // tool's cryptic error. One line naming the free GB makes the cause obvious to whoever reads the
    // log; the hygiene cron and the autoscaler's disk alarm own the fix.
    const startFree = freeGB();
    if (startFree !== null) append(`\n[devcloud] free disk on this workspace: ${startFree} GB\n`);
    // Cleared when the job's outcome is decided (below): a read of the marker still in flight then can no
    // longer turn a finished job into a cancelled one after its exit code was chosen.
    let watching = true;
    const cancelTimer = setInterval(async () => {
        if (cancelled || !watching) return;
        const m = await store.get(`jobs/${spec.id}/cancel`).catch(() => null);
        if (!watching || !isCancelledJob(m)) return;
        cancelled = true;
        append("\n[devcloud] cancelled by the client, killing the job and freeing this workspace\n");
        await flush(true);
        killTree(currentChild);
    }, cfg.cancelPollMs);
    cancelTimer.unref();
    let exit = 0;
    let tmp = null;
    try {
        // --- sync: fetch new commits from the bundle, checkout sha, clean (keep warm caches), apply patch
        let s = Date.now();
        fs.mkdirSync(cfg.jobs, { recursive: true });
        fs.mkdirSync(cfg.tmp, { recursive: true });
        tmp = fs.mkdtempSync(path.join(cfg.tmp, "job-"));
        if (!fs.existsSync(path.join(dir, ".git"))) {
            exit = await step("git", ["init", "-q", dir], { cwd: cfg.jobs });
            if (exit) throw new Error("git init failed");
        }
        sh("git", ["-C", dir, "config", "core.autocrlf", "false"]);
        sh("git", ["-C", dir, "config", "gc.auto", "0"]);
        if (spec.bundle) {
            const b = await store.get(`jobs/${spec.id}/bundle`);
            if (!b) throw new Error("bundle missing in GCS");
            fs.writeFileSync(path.join(tmp, "b.bundle"), b);
            append(`[devcloud] bundle ${(b.length / 1048576).toFixed(1)} MB\n`);
            exit = await step("git", [
                "fetch",
                "-q",
                "--no-tags",
                path.join(tmp, "b.bundle"),
                `HEAD:refs/devcloud/in/${spec.id}`,
            ]);
            if (exit)
                throw new Error(
                    "bundle fetch failed (prerequisite missing? the client re-sends a full bundle on retry)",
                );
        }
        exit = await step("git", ["checkout", "-q", "-f", "--detach", spec.sha]);
        if (exit) throw new Error(`sha ${spec.sha} not in workspace (stale known list?)`);
        try {
            attest.sha = sh("git", ["-C", dir, "rev-parse", "HEAD"]).trim();
        } catch (e) {
            log("attest sha", e.message);
        }
        const keep = [...WARM_KEEP, ...cfg.cleanKeep];
        exit = await step("git", ["clean", "-q", "-ffdx", ...keep.flatMap((k) => ["-e", k])]);
        // spec v2 binds the run to the work the client meant: verified only when the spec carries a value
        // (v1 never did, and runs exactly as before). A mismatch REFUSES the job (exit 65): the delta is not
        // applied and the command never runs.
        const v2 = spec.v === 2;
        let patchFile = null;
        let patchBytes = null;
        if (spec.patch) {
            const p = await store.get(`jobs/${spec.id}/patch`);
            if (p && p.length) patchBytes = p;
            else append("[devcloud] the spec names a patch but jobs/<id>/patch is missing or empty\n");
        }
        attest.deltaDigest = sha256hex(patchBytes);
        if (v2 && spec.deltaDigest && String(spec.deltaDigest).toLowerCase() !== attest.deltaDigest) {
            refusal = {
                reason: "delta digest mismatch",
                mismatch: { deltaDigest: { expected: String(spec.deltaDigest), actual: attest.deltaDigest } },
            };
            throw new Error(
                `the delta is not the one the client sent (deltaDigest ${spec.deltaDigest}, received ${attest.deltaDigest})`,
            );
        }
        // The throwaway view the attestation reads (stageTree): staged BEFORE the apply when a delta travels,
        // so the paths it ADDS are known while they can still be cleared.
        let stage = null;
        if (patchBytes) {
            patchFile = path.join(tmp, "w.patch");
            fs.writeFileSync(patchFile, patchBytes);
            append(`[devcloud] patch ${(patchBytes.length / 1024).toFixed(1)} KB\n`);
            // A previous job's copy of a file this delta ADDS, kept by the clean under a warm-cache path, made
            // `git apply` refuse the whole delta (see clearAddedLeftovers). Never fatal: on any error here the
            // apply below runs exactly as it always did.
            try {
                const base = attest.sha || spec.sha;
                stage = await stageTree(dir, tmp, base, patchFile);
                const cleared = clearAddedLeftovers(dir, await addedPaths(stage, base));
                if (cleared.length)
                    append(
                        `[devcloud] removed ${cleared.length} stale copy(ies) of path(s) this delta adds, left under a kept path by a previous job: ${cleared.slice(0, 10).join(", ")}${cleared.length > 10 ? ", ..." : ""}\n`,
                    );
            } catch (e) {
                stage = null;
                append(
                    `[devcloud] could not stage the delta before applying it: ${String(e.message || e).slice(0, 300)}\n`,
                );
            }
            exit = await step("git", ["apply", "--binary", "--whitespace=nowarn", patchFile]);
            if (exit) throw new Error("patch did not apply");
        }
        // The tree the command is about to see (every version; enforced for v2 + expectTree). Fail-open for
        // the record (a failed attestation is logged, tree stays null) and fail-CLOSED for the check: a v2
        // spec that names a tree is never run on a checkout whose tree could not be proven.
        let att = null;
        let attErr = "";
        const ta = Date.now();
        try {
            if (!stage) stage = await stageTree(dir, tmp, attest.sha || spec.sha, patchFile);
            att = await attestTree(stage, keep);
            attest.tree = att.tree;
            append(
                `[devcloud] attest sha ${attest.sha} delta ${attest.deltaDigest.slice(0, 12)} tree ${att.tree}` +
                    `${att.untracked.length ? ` - ${att.untracked.length} untracked path(s) survived the clean` : ""}` +
                    ` (${((Date.now() - ta) / 1000).toFixed(1)}s)\n`,
            );
        } catch (e) {
            attErr = String(e.message || e).slice(0, 300);
            append(`[devcloud] attest: the tree could not be computed: ${attErr}\n`);
        }
        if (v2 && spec.expectTree) {
            const want = String(spec.expectTree).toLowerCase();
            const mismatch = {};
            if (!att) mismatch.tree = { expected: want, actual: null, error: attErr };
            else if (att.tree !== want) mismatch.tree = { expected: want, actual: att.tree };
            if (att && att.untracked.length)
                mismatch.untracked = { count: att.untracked.length, sample: att.untracked.slice(0, 20) };
            if (Object.keys(mismatch).length) {
                refusal = { reason: att ? "tree mismatch" : "tree unverifiable", mismatch };
                throw new Error(
                    att
                        ? `the checkout is not the tree the client sent (expectTree ${want}, actual ${att.tree}` +
                              `${att.untracked.length ? `, ${att.untracked.length} untracked path(s) the clean did not remove` : ""})`
                        : `expectTree ${want} could not be verified (${attErr})`,
                );
            }
        }
        phases.sync = Math.round((Date.now() - s) / 100) / 10;
        await publishKnown(repo, dir, spec.sha);
        // --- install only when the lockfile changed since the last install in this checkout
        s = Date.now();
        const lock = path.join(dir, "pnpm-lock.yaml");
        if (fs.existsSync(lock) && !spec.noInstall) {
            const h = crypto.createHash("sha256").update(fs.readFileSync(lock)).digest("hex");
            const mark = path.join(dir, "node_modules", ".devcloud-lock");
            if (!fs.existsSync(mark) || fs.readFileSync(mark, "utf8") !== h) {
                exit = await step(
                    "pnpm",
                    ["install", "--frozen-lockfile", "--prefer-offline", "--reporter=append-only"],
                    { env: { ...process.env, CI: "1" }, timeoutSec: 1800 },
                );
                if (exit) throw new Error("pnpm install failed");
                fs.writeFileSync(mark, h);
            } else append("[devcloud] node_modules up to date (lockfile unchanged)\n");
        }
        phases.install = Math.round((Date.now() - s) / 100) / 10;
        // --- run
        s = Date.now();
        // DEVCLOUD_JOB_ID / DEVCLOUD_BUCKET: a job script may upload artefacts to jobs/<id>/ (watch-faces cloud-job.ps1).
        const env = {
            ...process.env,
            CI: "1",
            FORCE_COLOR: "0",
            NODE_OPTIONS: process.env.NODE_OPTIONS || "--max-old-space-size=16384",
            DEVCLOUD_JOB_ID: spec.id,
            DEVCLOUD_BUCKET: cfg.bucket,
            ...(spec.env || {}),
        };
        if (turboToken && !env.TURBO_TOKEN)
            Object.assign(env, { TURBO_API: cfg.turboApi, TURBO_TEAM: "dragos", TURBO_TOKEN: turboToken });
        append(`\n[devcloud] run on ${cfg.name} (${os.cpus().length} vCPU): ${spec.cmd}\n`);
        if (isWin) {
            const js = path.join(cfg.tmp, `devcloud-job-${spec.id}.ps1`);
            fs.writeFileSync(js, winScript(spec));
            try {
                exit = await step(
                    "pwsh",
                    ["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", js],
                    { env, timeoutSec: spec.timeoutSec || 3600 },
                );
            } finally {
                fs.rmSync(js, { force: true });
            }
        } else {
            exit = await step("bash", ["-lc", spec.cmd], { env, timeoutSec: spec.timeoutSec || 3600 });
        }
        phases.run = Math.round((Date.now() - s) / 100) / 10;
    } catch (e) {
        if (e instanceof CancelledError) {
            // a cancel that landed between two steps: the next one was never started (see step())
            exit = 125;
        } else if (refusal) {
            append(`\n[devcloud] REFUSED (${refusal.reason}): ${e.message} - the command was NOT run\n`);
            exit = 65;
        } else {
            append(`\n[devcloud] ERROR: ${e.message}\n`);
            if (!exit) exit = 1;
        }
    }
    if (tmp) {
        try {
            fs.rmSync(tmp, { recursive: true, force: true });
        } catch (e) {
            log("tmp cleanup", e.message);
        }
    }
    // Stop watching for a cancel and PUBLISH a result either way. The result is what ends the client's
    // wait, so a killed job must still write one - otherwise a cancel would trade a 25-min hold for a
    // 60-min timeout, which is the bug this whole marker exists to remove. 125 is "command not run to
    // completion" (the shell's own convention for a killed child), distinct from a red suite (exit 1).
    // ALWAYS 125, whatever the killed process answered: SIGKILL leaves no exit code (read as 1) and
    // `taskkill /F` reports 1, so the old `exit || 125` published `exit: 1, cancelled: true` - a red suite's
    // code (measured 2026-12-19, codai e2e cloud job 20261219-093940-7b7fa3). A refusal or a timeout that
    // raced the cancel reports the cancel too (its `reason` is kept): the client asked for the job to stop.
    clearInterval(cancelTimer);
    watching = false;
    if (cancelled) {
        exit = 125;
        append("\n[devcloud] exit 125 (cancelled by the client)\n");
    }
    append(`\n[devcloud] exit ${exit}\n`);
    const logLanded = await finalFlush();
    return publish(exit, cancelled, { ...(refusal ?? {}), ...(logLanded ? {} : { logComplete: false }) });
}

// Busy = any login session (`who`, or an sshd session process: covers notty sessions such as VS Code Remote-SSH and `gcloud compute ssh --command`) or 1-min load above devcloud-busy-load.
function interactiveBusy() {
    if (!cfg.interactive || isWin) return false;
    try {
        if (execFileSync("who", { encoding: "utf8", timeout: 5000 }).trim()) return true;
        const ps = execFileSync("ps", ["-eo", "args="], { encoding: "utf8", timeout: 5000 });
        if (/^sshd(-session)?: [^ ]+@(notty|pts)/m.test(ps)) return true;
        return Number(fs.readFileSync("/proc/loadavg", "utf8").split(" ")[0]) > cfg.busyLoad;
    } catch {
        return false;
    }
}

// Azure nodes are EPHEMERAL: idle = delete the node's own resource group (VM, disk, NIC, public IP, NSG,
// VNet). Nothing keeps billing, and nothing stays behind in a subscription that may turn read-only. Pure.
export function armDeleteGroupUrl(subscription, resourceGroup) {
    return `https://management.azure.com/subscriptions/${subscription}/resourcegroups/${resourceGroup}?api-version=2021-04-01`;
}
// The hard lifetime of an Azure node in hours (attribute devcloud-max-hours, default 12; <= 0 or junk = 12):
// the systemd timer deletes the node past it even when the runner itself is wedged. Pure.
export function azureMaxHours(v) {
    const n = Number(v);
    return Number.isFinite(n) && n > 0 ? n : 12;
}
async function deleteSelf(why) {
    // Announce first, then look at the queue one last time: a client that queued in the last second sees
    // `deleting` (and fails over) or its job is still here (and the node stays).
    await store
        .put(
            `ws/${cfg.ws}/heartbeat`,
            JSON.stringify({ at: new Date().toISOString(), host: cfg.name, state: "deleting" }),
            "application/json",
        )
        .catch(() => {});
    if (why !== "ttl") {
        const q = await store.list(`ws/${cfg.ws}/queue/`).catch(() => []);
        if (q.length) {
            log("self-delete skipped: the queue is not empty");
            return false;
        }
    }
    log(`${why} -> delete resource group ${cfg.resourceGroup} (ephemeral Azure node)`);
    try {
        const t = await azureToken("https://management.azure.com/");
        const r = await fetch(armDeleteGroupUrl(cfg.project, cfg.resourceGroup), {
            method: "DELETE",
            headers: { Authorization: `Bearer ${t}` },
            signal: T(60_000),
        });
        if (r.status !== 202 && r.status !== 200) {
            log("self-delete refused", r.status, (await r.text()).slice(0, 300));
            return false;
        }
        return true;
    } catch (e) {
        log("self-delete failed", e.message);
        return false;
    }
}

async function suspendSelf() {
    // Only a GCE workspace can suspend itself; an FS executor has no VM (its idleMin is 0 anyway).
    if (store.kind !== "gcs") return false;
    if (interactiveBusy()) {
        log("idle timer hit, interactive session or load present -> stay up");
        return false;
    }
    if (cfg.provider === "azure") return deleteSelf(`idle ${cfg.idleMin} min`);
    log(`idle ${cfg.idleMin} min -> suspend`);
    await store
        .put(
            `ws/${cfg.ws}/heartbeat`,
            JSON.stringify({ at: new Date().toISOString(), host: cfg.name, state: "suspending" }),
            "application/json",
        )
        .catch(() => {});
    await api(
        `https://compute.googleapis.com/compute/v1/projects/${cfg.project}/zones/${cfg.zone}/instances/${cfg.name}/suspend`,
        { method: "POST" },
    ).catch((e) => log("suspend failed", e.message));
}

// One look at the queue - what main() does every tick and what runOnce() exposes: retire the head entry
// when the client cancelled or abandoned it, or claim it and run it to a published result. `hooks.claimed`
// / `hooks.finished` wrap the run (busy marker, heartbeat; see main()). Returns what happened:
// empty (nothing queued), retired, lost (not readable, or another runner claimed it first), ran.
async function processNext(hooks = {}) {
    let items = [];
    try {
        items = (await store.list(`ws/${cfg.ws}/queue/`)).sort((a, b) => a.name.localeCompare(b.name));
    } catch (e) {
        log("list", e.message);
    }
    if (!items.length) return { state: "empty" };
    const it = items[0];
    const raw = await store.get(it.name).catch(() => null);
    // The client cancelled a job that is still QUEUED (2026-12-15): retire it without running it.
    // The id is read from the queue object NAME rather than the spec body, so a spec the client
    // could not parse still retires - the marker is the client's instruction either way.
    const qid = String(it.name)
        .replace(/\.json$/, "")
        .split("/")
        .pop();
    if (qid && isCancelledJob(await store.get(`jobs/${qid}/cancel`).catch(() => null))) {
        await store.claim(it);
        log("cancelled while queued, retired without running", it.name);
        return { state: "retired", id: qid };
    }
    if (raw && isAbandonedSpec(raw)) {
        // Retire it through the normal path (delete-on-claim, so no second runner can also take
        // it) and run nothing: the client has already recorded this job as result-less.
        await store.claim(it);
        log("abandoned, retired without running", it.name);
        return { state: "retired", id: qid };
    }
    if (!raw || !(await store.claim(it))) return { state: "lost", id: qid };
    const spec = parseSpec(raw, qid);
    log("claimed", spec.id, spec.cmd);
    const ctx = hooks.claimed ? await hooks.claimed(spec) : undefined;
    let exit;
    try {
        exit = await runJob(spec);
    } finally {
        // no-op after a published result; a job that died before publishing stops refreshing its `alive`
        await stopAlive(false);
        if (hooks.finished) await hooks.finished(spec, ctx);
    }
    return { state: "ran", id: spec.id, exit };
}

/**
 * ONE pass of the runner against `transport` - the real claim / checkout / attest / run / publish code,
 * without the loop, the heartbeat or any GCE call. For tests and for a local executor that schedules
 * itself. With an fs transport the checkouts default to <root>/work; `opts` overrides
 * { work, jobs, tmp, name, ws, cleanKeep, cancelPollMs, aliveSec }. One runner per process: the configuration
 * is module state.
 */
export async function runOnce(transport, opts = {}) {
    configure(transport, fsConfig(transport, opts));
    return processNext({ claimed: (spec) => markBusy(spec), finished: (spec) => clearBusy(spec.id) });
}

async function main() {
    // The transport is chosen by the environment; unset = gcs, which is what every workspace VM runs.
    const mode = (process.env.DEVCLOUD_TRANSPORT || "gcs").trim().toLowerCase();
    if (mode === "fs") {
        if (!process.env.DEVCLOUD_FS_ROOT) throw new Error("DEVCLOUD_TRANSPORT=fs needs DEVCLOUD_FS_ROOT=<dir>");
        const t = fsTransport(process.env.DEVCLOUD_FS_ROOT);
        configure(t, fsConfig(t));
    } else if (mode === "gcs") {
        const c = await gcsConfig();
        if (!c.bucket || !c.ws) throw new Error("metadata devcloud-bucket / devcloud-ws missing");
        configure(gcsTransport(c.bucket), c);
    } else {
        throw new Error(`DEVCLOUD_TRANSPORT=${mode}: expected gcs or fs`);
    }
    // `--ttl-check` (Azure, systemd timer every 10 min): past devcloud-max-hours of uptime the node deletes
    // itself whatever the runner is doing - the backstop for a wedged agent on a VM nothing else would stop.
    if (process.argv.includes("--ttl-check")) {
        const max = azureMaxHours(await attr("devcloud-max-hours", "12"));
        const upH = os.uptime() / 3600;
        if (cfg.provider === "azure" && upH > max) {
            log(`uptime ${upH.toFixed(1)} h > ${max} h`);
            await deleteSelf("ttl");
        }
        return;
    }
    // `--once`: one pass, then exit (a local executor driven by its own scheduler).
    if (process.argv.includes("--once")) {
        const r = await processNext({ claimed: (spec) => markBusy(spec), finished: (spec) => clearBusy(spec.id) });
        log("once", JSON.stringify(r));
        return;
    }
    // Windows has no ssh path: publish the tail of the previous run's log (agent-loop.ps1 appends to it), so a
    // hang or crash is diagnosable from gs://<bucket>/ws/<ws>/agent-log-tail.
    if (isWin && store.kind === "gcs") {
        try {
            const t = fs.readFileSync("C:\\devcloud\\agent.log");
            await store.put(
                `ws/${cfg.ws}/agent-log-tail`,
                t.subarray(Math.max(0, t.length - 65536)),
                "text/plain; charset=utf-8",
            );
        } catch (e) {
            log("log tail", e.message);
        }
    }
    await loadTurbo();
    // Startup: a VM that just came up may already hold a claim from its previous disk. Never fatal.
    await healKnownClaims().catch((e) => log("heal", e.message));
    // Same reason, for the busy marker: a process that starts clean must not leave a peer looking busy.
    await clearStaleBusyOnStart();
    // Stale scratch sweep (2026-12-17): /tmp/job-* dirs from killed jobs accumulate (one mkdtemp per
    // job, removed only on the happy path), and a kill mid-fetch leaves pack tempfiles behind. Remove
    // our own tmp dirs older than 6 h - nothing else in the system temp is ever touched.
    try {
        const tdp = cfg.tmp;
        for (const d of fs.readdirSync(tdp)) {
            if (!/^job-/.test(d)) continue;
            const full = path.join(tdp, d);
            const st = fs.statSync(full, { throwIfNoEntry: false });
            if (st && Date.now() - st.mtimeMs > 6 * 3600_000) fs.rmSync(full, { recursive: true, force: true });
        }
    } catch (e) {
        log("tmp sweep", e.message);
    }
    log(
        "agent up",
        JSON.stringify({
            transport: store.kind,
            interactive: cfg.interactive,
            ws: cfg.ws,
            bucket: cfg.bucket,
            zone: cfg.zone,
            idleMin: cfg.idleMin,
            vcpu: os.cpus().length,
            secretProject: cfg.secretProject,
            turbo: !!turboToken,
        }),
    );
    let lastWork = Date.now();
    let lastBusyCheck = 0;
    let lastHb = 0;
    let lastHeal = 0;
    let lastTick = Date.now();
    let lastSelfCheck = Date.now();
    // Watchdog: timers still fire while the loop awaits. No loop pass for 5 min outside a job = something
    // hung -> exit; systemd (Restart=always) / agent-loop.ps1 start a fresh agent.
    let inJob = false;
    let loopAt = Date.now();
    setInterval(() => {
        if (!inJob && Date.now() - loopAt > 300_000) {
            log("watchdog: loop stalled", Math.round((Date.now() - loopAt) / 1000), "s, exiting");
            process.exit(3);
        }
    }, 30_000).unref();
    const hb = (state) =>
        (async () => {
            const body = JSON.stringify({
                at: new Date().toISOString(),
                host: cfg.name,
                state,
                idleSec: Math.round((Date.now() - lastWork) / 1000),
                freeGB: freeGB(),
            });
            await store.put(`ws/${cfg.ws}/heartbeat`, body, "application/json").catch(() => {});
            // Per-NODE heartbeat (2026-12-17): the shared key above is last-writer-wins, so with several
            // nodes of one repo the autoscaler cannot tell WHICH node is idle - one small object per node
            // lets scale-down and the disk alarm read each node honestly.
            await store.put(`ws/${cfg.ws}/nodes/${cfg.name}.json`, body, "application/json").catch(() => {});
        })();
    // Around every claimed job: the busy marker for its whole duration, a heartbeat, the turbo token.
    const jobHooks = {
        claimed: async (spec) => {
            await markBusy(spec);
            await hb("busy");
            if (!turboToken) await loadTurbo();
            inJob = true;
            // The marker's TTL is short (BUSY_TTL_SEC) so a killed agent cannot wedge a peer's heal;
            // refresh it while the job really runs, or a long job would look like a dead one.
            const busyTimer = setInterval(() => void markBusy(spec), 60_000);
            busyTimer.unref();
            return busyTimer;
        },
        finished: async (spec, busyTimer) => {
            clearInterval(busyTimer);
            inJob = false;
            loopAt = Date.now();
            await clearBusy(spec.id);
        },
    };
    for (;;) {
        loopAt = Date.now();
        // a jump in wall time = we were suspended; restart the idle clock and refresh the token
        if (Date.now() - lastTick > 30_000) {
            const gapSec = Math.round((Date.now() - lastTick) / 1000);
            log("resumed after", gapSec, "s");
            lastWork = Date.now();
            tok.exp = 0;
            lastHb = 0;
            // A long freeze (suspend/resume, a reset, a wedged event loop) leaves this process with a
            // stale in-memory view of the world; exit so the supervisor (systemd Restart=always on
            // Linux, agent-loop.ps1 on Windows) starts a clean one. 5 min is far above the 1 s loop
            // tick, so only a real freeze qualifies, and never while a job is running.
            if (gapSec > 300 && !inJob) {
                log("long wake, exiting so the supervisor starts a fresh agent");
                process.exit(0);
            }
        }
        lastTick = Date.now();
        const next = await processNext(jobHooks);
        if (next.state === "retired") continue;
        if (next.state === "ran") {
            lastWork = Date.now();
            lastTick = Date.now();
            continue;
        }
        if (Date.now() - lastHb > 30_000) {
            lastHb = Date.now();
            await hb("idle");
        }
        // Same cadence as the idle heartbeat: re-check the claims against the disk we actually have.
        if (Date.now() - lastHeal > 30_000) {
            lastHeal = Date.now();
            await healKnownClaims().catch((e) => log("heal", e.message));
        }
        // interactive devbox: every 30 s, a login session or load counts as work (idle clock restarts)
        if (cfg.interactive && Date.now() - lastBusyCheck > 30_000) {
            lastBusyCheck = Date.now();
            if (interactiveBusy()) lastWork = Date.now();
        }
        // Windows has no `gcloud compute ssh` restart path: while idle, adopt a newer agent pushed to metadata by
        // workspace.ps1 -UpdateAgent and exit; the agent-loop.ps1 wrapper starts the new file.
        if (isWin && store.kind === "gcs" && Date.now() - lastSelfCheck > 60_000) {
            lastSelfCheck = Date.now();
            const fresh = await attr("runner-agent", "");
            const self = process.argv[1];
            // Compared trimmed on both sides: the metadata value is what gcloud read from a
            // file, so whether it carries the file's final newline is gcloud's business, and a
            // mismatch that is only a newline restarts the agent every minute forever.
            if (fresh.length > 1000 && fresh.trim() !== fs.readFileSync(self, "utf8").trim()) {
                fs.writeFileSync(self, fresh);
                log("agent updated from metadata, restarting");
                process.exit(0);
            }
        }
        if (cfg.idleMin > 0 && Date.now() - lastWork > cfg.idleMin * 60_000) {
            const did = await suspendSelf();
            lastWork = Date.now();
            if (did) await new Promise((r) => setTimeout(r, 20_000));
            continue;
        }
        await new Promise((r) => setTimeout(r, 1000));
    }
}

// Start the agent ONLY when node runs this file as its program: systemd's ExecStart and the Windows
// agent-loop.ps1 wrapper both run `node <dir>/runner-agent.mjs`. An import (a test, a local executor calling
// runOnce) starts nothing. import.meta.main (node >= 24.2) is authoritative; an older node compares the
// real paths of argv[1] and this module (case-folded on Windows).
function invokedDirectly() {
    if (typeof import.meta.main === "boolean") return import.meta.main;
    const entry = process.argv[1];
    if (!entry) return false;
    try {
        const self = fs.realpathSync(fileURLToPath(import.meta.url));
        const argv1 = fs.realpathSync(path.resolve(entry));
        return isWin ? self.toLowerCase() === argv1.toLowerCase() : self === argv1;
    } catch {
        return false;
    }
}
if (invokedDirectly()) {
    main().catch((e) => {
        console.error(e);
        process.exit(1);
    });
}
