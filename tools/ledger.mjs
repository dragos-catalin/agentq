#!/usr/bin/env node
// ledger - run the Codwen ledger engine (@codwen/standard) from an agentq
// checkout, with no global install.
//
// The ledger is one append-only, git-native record log for trackers, handoffs
// and memory notes; its CLI is `node bin/codwen.mjs <kind> <cmd> ...`. An agentq
// agent should not have to know where that package lives nor install it, so this
// wrapper resolves the entry and forwards the arguments verbatim - the same
// shape the generated `scripts/<kind>.mjs` shim uses inside a project.
//
// Usage:
//   node tools/ledger.mjs track   add --id X --title "..."
//   node tools/ledger.mjs handoff add --note "..."
//   node tools/ledger.mjs memory  add --group topic --note "..."
//
// The exit code is the child's; 2 for a bad call, 1 if the child could not be
// spawned. Every argument after the kind is passed through untouched (a value
// with spaces stays ONE argument), never re-parsed by a shell.

import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";

const KINDS = new Set(["track", "handoff", "memory"]);
// This machine keeps the source checkout here; the global npm root is the
// fallback for any other machine.
const STANDARD_BIN = "E:\\gh\\standard\\bin\\codwen.mjs";

const USAGE =
    "usage: node tools/ledger.mjs <track|handoff|memory> <cmd> [...args]\n" +
    '  e.g. node tools/ledger.mjs track add --id X --title "..."\n';

// Resolve the codwen CLI entry: the local @codwen/standard checkout first, then
// the copy under the global npm root. Returns null when neither exists, so the
// caller prints one actionable line instead of a stack trace.
function resolveCli() {
    if (existsSync(STANDARD_BIN)) return STANDARD_BIN;
    const npm = process.platform === "win32" ? "npm.cmd" : "npm";
    const root = spawnSync(npm, ["root", "-g"], { encoding: "utf8" });
    if (root.status === 0 && root.stdout) {
        const candidate = join(root.stdout.trim(), "@codwen", "standard", "bin", "codwen.mjs");
        if (existsSync(candidate)) return candidate;
    }
    return null;
}

const [, , kind, ...args] = process.argv;

if (!kind) {
    process.stderr.write(USAGE);
    process.exit(2);
}
if (!KINDS.has(kind)) {
    process.stderr.write(`ledger: unknown kind '${kind}' (expected track, handoff or memory)\n`);
    process.exit(2);
}

const entry = resolveCli();
if (!entry) {
    process.stderr.write("ledger: codwen CLI not found (expected E:\\gh\\standard or a global @codwen/standard)\n");
    process.exit(2);
}

// spawnSync with an ARRAY of args: no shell, so a flag value that contains
// spaces or quotes reaches the CLI exactly as written. stdio is inherited so the
// ledger's own output (the item lines, the commit sha) reaches the caller.
const child = spawnSync(process.execPath, [entry, kind, ...args], { stdio: "inherit" });
process.exit(child.status === null ? 1 : child.status);
