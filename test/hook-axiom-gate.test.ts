import { execFile, spawnSync } from "node:child_process";
import { createHash, createHmac, randomBytes } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";

// Invoke-AxiomDaemonGate (ps/hooks/hook-pre.ps1) against a fake protocol-2 daemon: a verdict only
// when the MAC verifies; anything else must return $null so the hook falls back to axiom.cmd.
const hookPre = resolve(import.meta.dirname, "../ps/hooks/hook-pre.ps1");
const pwsh = process.platform === "win32" ? "pwsh.exe" : "pwsh";
const hasPwsh = spawnSync(pwsh, ["-NoProfile", "-Command", "1"]).status === 0;

type Mode = "ok" | "badmac" | "status";
let mode: Mode = "ok";
let seen: { url?: string; cwd?: string; body?: string } = {};
const key = randomBytes(32);
const out = '{"permissionDecision":"deny","reason":"x"}';
let server: Server;
let home: string;

// Async on purpose: spawnSync would block this event loop, so the fake daemon could never answer.
function runGate(): Promise<string> {
    const script = `
$ast = [Management.Automation.Language.Parser]::ParseFile('${hookPre}', [ref]$null, [ref]$null)
$fn = $ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Invoke-AxiomDaemonGate' }, $true)[0]
. ([scriptblock]::Create($fn.Extent.Text))
$v = Invoke-AxiomDaemonGate '{"tool_name":"x"}' 'E:\\a b' @('--stdin', '--fail-open', '--format', 'auto')
if ($v) { "EXIT=$($v.Exit);OUT=$($v.Out)" } else { 'NULL' }`;
    return new Promise((done) => {
        execFile(
            pwsh,
            ["-NoProfile", "-Command", script],
            { env: { ...process.env, AXIOM_DAEMON_STATE: join(home, ".axiom", "daemon.json") }, encoding: "utf8" },
            (_err, stdout) => done(String(stdout).trim()),
        );
    });
}

describe.skipIf(!hasPwsh)(
    "hook-pre Invoke-AxiomDaemonGate",
    () => {
        beforeAll(async () => {
            server = createServer((req, res) => {
                const chunks: Buffer[] = [];
                req.on("data", (c: Buffer) => chunks.push(c));
                req.on("end", () => {
                    // `req.url` is string | undefined in the types but a server request always carries one;
                    // `?? ""` keeps the assignment inside the declared optional-string shape under
                    // exactOptionalPropertyTypes (TS2375 broke `pnpm typecheck` on CI, 2026-12-18).
                    seen = {
                        url: req.url ?? "",
                        cwd: String(req.headers["x-axiom-cwd"]),
                        body: Buffer.concat(chunks).toString(),
                    };
                    if (mode === "status") {
                        res.writeHead(421).end("outside");
                        return;
                    }
                    const nonce = String(req.headers["x-axiom-nonce"]);
                    const body = Buffer.from(out, "utf8");
                    const sha = createHash("sha256").update(body).digest("hex");
                    let mac = createHmac("sha256", key).update(`${nonce}\n2\n${sha}`).digest("hex");
                    if (mode === "badmac") mac = mac.replace(/^./, mac[0] === "0" ? "1" : "0");
                    res.writeHead(200, { "x-axiom-exit": "2", "x-axiom-mac": mac, "content-length": body.length });
                    res.end(body);
                });
            });
            await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
            const port = (server.address() as { port: number }).port;
            home = mkdtempSync(join(tmpdir(), "agentq-axgate-"));
            mkdirSync(join(home, ".axiom"));
            writeFileSync(
                join(home, ".axiom", "daemon.json"),
                JSON.stringify({
                    protocol: 2,
                    pid: 1,
                    host: "127.0.0.1",
                    port,
                    version: "t",
                    roots: [],
                    key: key.toString("hex"),
                }),
            );
        });
        afterAll(() => {
            server?.close();
            if (home) rmSync(home, { recursive: true, force: true });
        });

        it("returns the daemon verdict when the MAC verifies", async () => {
            mode = "ok";
            expect(await runGate()).toBe(`EXIT=2;OUT=${out}`);
            expect(seen.url).toBe("/v1/gate?a=--stdin&a=--fail-open&a=--format&a=auto");
            expect(decodeURIComponent(seen.cwd ?? "")).toBe("E:\\a b");
            expect(seen.body).toBe('{"tool_name":"x"}');
        });

        it("returns no verdict on a bad MAC or a non-200 answer", async () => {
            for (const m of ["badmac", "status"] as const) {
                mode = m;
                seen = {};
                expect(await runGate()).toBe("NULL");
                expect(seen.url).toBeDefined();
            }
        });
    },
    60_000,
);
