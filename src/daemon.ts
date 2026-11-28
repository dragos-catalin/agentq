import { randomBytes, timingSafeEqual } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type IncomingMessage, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { AcpError, Coordinator, ERR, type CoordinatorOptions, type MarkState, type Owner } from "./core.ts";
import { verifyChain } from "./journal.ts";

/**
 * ACP-Lock daemon: JSON-RPC 2.0 over HTTP on 127.0.0.1 with a bearer token.
 * Discovery file `<dir>/daemon.json` (mode 0600) holds { url, token, pid }.
 */
export const PROTOCOL = "acp-lock/0.1";
const MAX_BODY = 64 * 1024;
const MAX_WAIT_MS = 30_000;

/** One message id; `<8 hex>.json` is the on-disk name, and the id is the whole path segment. */
const MSG_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;

/** Read every readable message file in a `msgs` store. The durable files are the source of truth. */
function readMsgs(msgsDir: string): Array<Record<string, unknown>> {
    let names: string[];
    try {
        names = readdirSync(msgsDir);
    } catch {
        return [];
    }
    const out: Array<Record<string, unknown>> = [];
    for (const name of names) {
        if (name.startsWith(".") || !name.endsWith(".json")) continue;
        try {
            const j = JSON.parse(readFileSync(join(msgsDir, name), "utf8")) as Record<string, unknown>;
            if (j && typeof j["id"] === "string") out.push(j);
        } catch {
            /* an unreadable file is skipped; the poll fallback still sees it later */
        }
    }
    return out;
}

export interface Daemon {
    url: string;
    token: string;
    coordinator: Coordinator;
    close(): Promise<void>;
}

type Params = Record<string, unknown>;

const str = (p: Params, k: string, required = true): string => {
    const v = p[k];
    if (typeof v === "string") return v;
    if (!required && v === undefined) return "";
    throw new AcpError(ERR.INVALID, `param "${k}" must be a string`);
};
const num = (p: Params, k: string): number | undefined => {
    const v = p[k];
    if (v === undefined) return undefined;
    if (typeof v === "number" && Number.isFinite(v)) return v;
    throw new AcpError(ERR.INVALID, `param "${k}" must be a number`);
};
const strArray = (p: Params, k: string): string[] => {
    const v = p[k];
    if (v === undefined) return [];
    if (!Array.isArray(v) || v.some((x) => typeof x !== "string"))
        throw new AcpError(ERR.INVALID, `param "${k}" must be an array of strings`);
    return v as string[];
};

function owner(p: Params): Owner {
    const o = (p["owner"] ?? {}) as Params;
    const pid = num(o, "pid");
    return {
        session: str(o, "session"),
        purpose: str(o, "purpose"),
        ...(pid !== undefined ? { pid } : {}),
        ...(typeof o["host"] === "string" ? { host: o["host"] } : {}),
    };
}

export async function startDaemon(
    opts: CoordinatorOptions & { port?: number; reapIntervalMs?: number },
): Promise<Daemon> {
    const c = new Coordinator(opts);
    const token = randomBytes(32).toString("hex");
    const waiters = new Set<() => void>();
    // One broadcast for the whole long-poll surface: coordinator changes (acquire/wait/…) and message
    // arrivals wake the SAME waiter set, so `msg.*` reuses the mechanism the ticket wait already has
    // instead of running a second, parallel one. A waiter that throws must not break the others (this
    // runs inside the coordinator's own change path).
    const broadcast = (): void => {
        for (const w of [...waiters]) {
            try {
                w();
            } catch {
                /* one waiter's failure is not the others' */
            }
        }
    };
    c.onChange(broadcast);

    /** The msgs store a `msg.*` call works on: the caller's explicit dir, else `<state dir>/msgs`. */
    const msgsDirOf = (p: Params): string => {
        const given = typeof p["msgsDir"] === "string" ? p["msgsDir"].trim() : "";
        const dir = given || (opts.dir ? join(opts.dir, "msgs") : "");
        if (!dir) throw new AcpError(ERR.INVALID, "msgsDir is required (no state dir to default to)");
        return dir;
    };

    /**
     * Long-poll the durable msgs store for a message addressed to one of `addresses` that is not already
     * `known`, resolving as soon as one appears or after `timeoutMs`. The files are the source of truth:
     * every wake re-reads the directory, so a message written straight to disk (a sender whose own daemon
     * call failed) is picked up on the next re-arm even without a notification.
     */
    const waitForMsgs = (
        msgsDir: string,
        addresses: Set<string>,
        excludeSession: string,
        purpose: string,
        known: Set<string>,
        timeoutMs: number,
    ): Promise<unknown> =>
        new Promise((resolve) => {
            const started = Date.now();
            const matching = (): Array<Record<string, unknown>> =>
                readMsgs(msgsDir).filter((m) => {
                    if (known.has(String(m["id"]))) return false;
                    if (purpose) {
                        const about = String(m["resource"] ?? "");
                        const pur = String(m["purpose"] ?? "");
                        if (about !== purpose && pur !== purpose) return false;
                    }
                    const from = (m["from"] ?? {}) as Params;
                    if (excludeSession && String(from["session"] ?? "") === excludeSession) return false;
                    const to = String(m["to"] ?? "");
                    return to === "any" || addresses.has(to);
                });
            const timer = setTimeout(
                () => settle({ messages: [], waitedMs: Date.now() - started, timeout: true }),
                Math.min(timeoutMs, MAX_WAIT_MS),
            );
            let settled = false;
            let busy = false;
            const settle = (v: unknown): void => {
                if (settled) return;
                settled = true;
                waiters.delete(onWake);
                clearTimeout(timer);
                resolve(v);
            };
            const check = (): void => {
                let found: Array<Record<string, unknown>> = [];
                try {
                    found = matching();
                } catch {
                    found = [];
                }
                if (found.length) settle({ messages: found, waitedMs: Date.now() - started, timeout: false });
            };
            const onWake = (): void => {
                if (busy) return;
                busy = true;
                queueMicrotask(() => {
                    busy = false;
                    if (!settled) check();
                });
            };
            // Register BEFORE the first scan: a message that lands between the two must still wake us.
            waiters.add(onWake);
            check();
        });

    /** Long-poll until the ticket is held, it disappears, or timeout. Waiting keeps the lease alive. */
    const wait = (id: string, timeoutMs: number): Promise<unknown> =>
        new Promise((resolve, reject) => {
            const check = (): boolean => {
                try {
                    const v = c.heartbeat(id);
                    if (v.held) {
                        done();
                        resolve(v);
                        return true;
                    }
                } catch (e) {
                    done();
                    reject(e);
                    return true;
                }
                return false;
            };
            const done = (): void => {
                waiters.delete(onChange);
                clearTimeout(timer);
            };
            let busy = false;
            const onChange = (): void => {
                if (busy) return;
                busy = true;
                queueMicrotask(() => {
                    busy = false;
                    check();
                });
            };
            const timer = setTimeout(
                () => {
                    done();
                    try {
                        resolve(c.view(c.get(id)));
                    } catch (e) {
                        reject(e);
                    }
                },
                Math.min(timeoutMs, MAX_WAIT_MS),
            );
            if (!check()) waiters.add(onChange);
        });

    const methods: Record<string, (p: Params) => unknown> = {
        "acp.hello": () => ({ protocol: PROTOCOL, pid: process.pid }),
        "acp.acquire": (p) => {
            const leaseMs = num(p, "leaseMs");
            const capacity = num(p, "capacity");
            return c.acquire({
                resource: str(p, "resource"),
                owner: owner(p),
                ...(leaseMs !== undefined ? { leaseMs } : {}),
                ...(capacity !== undefined ? { capacity } : {}),
            });
        },
        "acp.wait": (p) => wait(str(p, "ticket"), num(p, "timeoutMs") ?? MAX_WAIT_MS),
        "acp.heartbeat": (p) => c.heartbeat(str(p, "ticket")),
        "acp.release": (p) => {
            const exit = num(p, "exit");
            c.release(str(p, "ticket"), exit);
            return { ok: true };
        },
        "acp.break": (p) => c.break(str(p, "ticket"), str(p, "reason"), str(p, "session")),
        "acp.mark": (p) => {
            const state = str(p, "state");
            if (!["frozen", "blocked", "clear"].includes(state))
                throw new AcpError(ERR.INVALID, "state must be frozen, blocked or clear");
            return c.mark(str(p, "resource"), state as MarkState | "clear", str(p, "reason"), str(p, "session"));
        },
        "acp.note": (p) => c.note(str(p, "message"), str(p, "session"), str(p, "resource", false) || undefined),
        "acp.lesson": (p) => c.lesson(str(p, "message"), str(p, "session"), str(p, "resource", false) || undefined),
        "acp.status": (p) => c.status(str(p, "resource", false) || undefined),
        "acp.journal": (p) => {
            const after = num(p, "after");
            const limit = num(p, "limit");
            const resource = str(p, "resource", false);
            return c.journal.read({
                ...(after !== undefined ? { after } : {}),
                ...(limit !== undefined ? { limit } : {}),
                ...(resource ? { resource } : {}),
            });
        },
        "acp.verifyJournal": () => {
            const all = c.journal.read();
            const broken = verifyChain(all);
            return { entries: all.length, ok: broken < 0, ...(broken >= 0 ? { brokenAt: all[broken]!.seq } : {}) };
        },
        // The directed agent-to-agent channel, as a wake-up on top of the durable files. `send` makes the
        // message exist (writing it only when the sender has not already) and wakes every long-poller;
        // `subscribe` is the long-poll. Files stay the source of truth, so a daemon that is down loses
        // nothing but punctuality: the fallback keeps polling.
        "msg.send": (p) => {
            const msgsDir = msgsDirOf(p);
            const id = str(p, "id");
            if (!MSG_ID_RE.test(id)) throw new AcpError(ERR.INVALID, `invalid message id "${id}"`);
            const file = join(msgsDir, `${id}.json`);
            let written = false;
            if (!existsSync(file)) {
                const record = (p["record"] ?? {}) as Record<string, unknown>;
                const body: Record<string, unknown> = { ...record, id };
                if (body["to"] === undefined) body["to"] = str(p, "to", false);
                mkdirSync(msgsDir, { recursive: true });
                const tmp = `${file}.${process.pid}.tmp`;
                writeFileSync(tmp, JSON.stringify(body), "utf8");
                renameSync(tmp, file);
                written = true;
            }
            broadcast();
            return { id, written, subscribers: waiters.size };
        },
        "msg.subscribe": (p) =>
            waitForMsgs(
                msgsDirOf(p),
                new Set(strArray(p, "addresses")),
                str(p, "excludeSession", false),
                str(p, "purpose", false),
                new Set(strArray(p, "known")),
                num(p, "timeoutMs") ?? 25_000,
            ),
    };

    const authOk = (req: IncomingMessage): boolean => {
        const h = req.headers.authorization ?? "";
        const got = Buffer.from(h.replace(/^Bearer\s+/i, ""));
        const want = Buffer.from(token);
        return got.length === want.length && timingSafeEqual(got, want);
    };

    const server: Server = createServer((req, res) => {
        const send = (status: number, body: unknown): void => {
            res.writeHead(status, { "content-type": "application/json" });
            res.end(JSON.stringify(body));
        };
        // Browsers send Origin; a local page must not drive the daemon even with a stolen token.
        if (req.method !== "POST" || req.url !== "/rpc" || req.headers.origin) return send(404, { error: "not found" });
        if (!authOk(req)) return send(401, { error: "unauthorized" });
        let size = 0;
        const chunks: Buffer[] = [];
        req.on("data", (d: Buffer) => {
            size += d.length;
            if (size > MAX_BODY) req.destroy();
            else chunks.push(d);
        });
        req.on("end", () => {
            let id: unknown = null;
            Promise.resolve()
                .then(() => {
                    const msg = JSON.parse(Buffer.concat(chunks).toString("utf8")) as {
                        id?: unknown;
                        method?: unknown;
                        params?: unknown;
                    };
                    id = msg.id ?? null;
                    const fn = typeof msg.method === "string" ? methods[msg.method] : undefined;
                    if (!fn) throw new AcpError(-32601, `method not found: ${String(msg.method)}`);
                    return fn((msg.params ?? {}) as Params);
                })
                .then(
                    (result) => send(200, { jsonrpc: "2.0", id, result: result ?? null }),
                    (e: unknown) => {
                        const err =
                            e instanceof AcpError
                                ? e
                                : new AcpError(e instanceof SyntaxError ? -32700 : -32603, (e as Error).message);
                        send(200, {
                            jsonrpc: "2.0",
                            id,
                            error: { code: err.code, message: err.message, ...(err.data ? { data: err.data } : {}) },
                        });
                    },
                );
        });
    });

    await new Promise<void>((resolve) => server.listen(opts.port ?? 0, "127.0.0.1", resolve));
    const url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/rpc`;
    const reaper = setInterval(() => c.reap(), opts.reapIntervalMs ?? 5_000);
    reaper.unref();
    let discovery: string | null = null;
    if (opts.dir) {
        mkdirSync(opts.dir, { recursive: true });
        discovery = join(opts.dir, "daemon.json");
        writeFileSync(discovery, JSON.stringify({ url, token, pid: process.pid, protocol: PROTOCOL }), { mode: 0o600 });
    }
    return {
        url,
        token,
        coordinator: c,
        close: () =>
            new Promise((resolve) => {
                clearInterval(reaper);
                if (discovery) rmSync(discovery, { force: true });
                server.closeAllConnections();
                server.close(() => resolve());
            }),
    };
}
