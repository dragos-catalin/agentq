#!/usr/bin/env node
// tracker-lint — one linter for every plan/tracker on this machine.
//
// A repo keeps its native tracker file (CSV, or Markdown tables) and declares
// how to read it in `.agentq/trackers.json` (see ../spec/tracker.schema.json).
// This tool turns that declaration into facts: it reads each tracker, maps the
// columns and the status vocabulary onto the unified schema, checks the shape
// that has actually drifted before (arity, duplicate ids, a status nobody
// mapped, a narrative id that points at nothing), and - in --scan mode - writes
// ONE merged cross-repo index that `agentq tracker` and the Vitals Tracking page
// read. There is no second source of truth: the per-repo file is written by
// hand, the mapping says how it is read, and the index is a rebuildable view.
//
// Usage:
//   node tracker-lint.mjs [--root <dir>] [--json] [--no-coverage]  validate one repo
//   node tracker-lint.mjs --scan <dir> [<dir> ...]       scan repos, write index
//   node tracker-lint.mjs --scan --all [--json]          scan every child of $HOME/gh
//
// Exit code = number of drift findings (capped at 255); 0 means the conventions
// hold. Read-only except the index file in --scan mode.
//
// Status-map coverage (on by default; --coverage asks for it explicitly and
// --no-coverage quiets the human lines - neither changes the findings or the
// exit code, and --json/the written index always carry the coverage object):
//   For every tracker this reports how the RAW status tokens actually present in
//   the file were mapped, so "no unmapped token" is provable from the output
//   rather than inferred from a clean exit code. A token counts as mapped when
//   status.map (or one of its patterns) has it AS SPELLED IN THE FILE - a CSV
//   cell is looked up verbatim (never trimmed or case-folded first), a markdown
//   cell is trimmed of the padding that is part of markdown's own syntax, and
//   this report uses that same raw
//   string, so the vocabulary of the report is the vocabulary of the mapping.
//   Per tracker the shape is:
//     { rows, tokens, mapped, unmapped, byToken: { "<raw token>": { rows, mapped } } }
//   rows = rows whose status was read, tokens = DISTINCT raw tokens, mapped and
//   unmapped = how many of those distinct tokens the map covers, byToken = the
//   per-token row count. The human output prints one line per tracker:
//     tracker <id>: <rows> row(s), <tokens> token(s), <mapped> mapped, <unmapped> unmapped (<token>=<rows>, ...)
//   An unmapped token stays a drift finding (kind "unmapped-status") and is
//   reported ONCE PER DISTINCT TOKEN - not once per row - with the row count in
//   the detail and ref = the first row that carried it, so a token repeated over
//   500 rows costs one finding rather than 500.

import { readFileSync, writeFileSync, existsSync, readdirSync, mkdirSync } from "node:fs";
import { join, dirname, resolve, basename } from "node:path";
import { homedir } from "node:os";
import { createRequire } from "node:module";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
// The single definition of root health lives in track.mjs (this file imports it
// so the scan and `track status` cannot disagree). track.mjs imports scanRepo
// from here in turn - an intentional, benign cycle: both are function
// declarations, so each binding is initialised before either module body runs.
import { rootIssueFor } from "./track.mjs";
// The ledger engine is reused, never re-implemented: the SAME readLedger + fold
// the writer folds a `*.ledger.jsonl` with turn records into items here, so the
// index cannot disagree with the fold. It is resolved DYNAMICALLY, the way the
// generated `scripts/track.mjs` shim resolves @codwen/standard, because ONE hard
// relative path cannot cover both layouts: "../../standard/src/ledger.mjs" is
// correct in this CHECKOUT (E:\gh\agentq\tools -> E:\gh\standard) but the INSTALLED
// copy lives one directory deeper, in ~\.copilot\bin, where the same specifier lands
// on C:\Users\vladu\standard - a directory that does not exist. The installed tool
// then died AT IMPORT, `validate-registry` exited 1, and the pre-commit refused EVERY
// commit on the machine ("`.agentq/trackers.json` does not match
// spec/tracker.schema.json") - measured 2026-12-01. The chain mirrors the shim: an
// explicit CODWEN_STANDARD, then the sibling checkout this repository's convention
// assumes, then a locally installed @codwen/standard, the global npm root, and this
// machine's known checkouts. THROW listing every path tried when none resolves:
// exporting undefined functions would fail much later and much less clearly.
const require = createRequire(import.meta.url);
// A GENERATOR, so the cheap candidates are tried first and the global-npm-root probe (a child process)
// is spent only when nothing on this machine resolves @codwen/standard by a cheaper route.
function* ledgerEngineCandidates() {
    const url = (root) => {
        const p = root ? join(root, "src", "ledger.mjs") : null;
        return p ? pathToFileURL(resolve(p)).href : null;
    };
    // An explicit CODWEN_STANDARD: the codwen CLI (<root>/bin/codwen.mjs) or the root itself.
    const explicit = process.env.CODWEN_STANDARD;
    if (explicit)
        for (const r of [explicit, dirname(explicit), dirname(dirname(explicit))]) {
            const u = url(r);
            if (u) yield u;
        }
    // The sibling checkout (E:\gh\agentq\tools -> E:\gh\standard) this repository's convention assumes.
    yield new URL("../../standard/src/ledger.mjs", import.meta.url).href;
    // A locally installed @codwen/standard. Resolve its exported entry (src/index.mjs) and go two levels up:
    // the package's `exports` map does not expose ./package.json, so resolving that threw
    // ERR_PACKAGE_PATH_NOT_EXPORTED on every install and the devDependency was never found. CI has no
    // sibling checkout, so tracker-lint and validate-registry failed there on every run from 12-17.
    try {
        const u = url(dirname(dirname(require.resolve("@codwen/standard"))));
        if (u) yield u;
    } catch {
        /* not installed locally; fall through */
    }
    // This machine's known checkout, then the conventional ~/standard.
    for (const r of ["E:/gh/standard", join(homedir(), "standard")]) {
        const u = url(r);
        if (u) yield u;
    }
    // The global npm root is the LAST resort: it costs a child process, and every route above is cheaper.
    // One shell string, not an args array - an args array with shell:true is DEP0190 in Node 24+.
    const npmRoot = spawnSync("npm root -g", { encoding: "utf8", shell: true });
    if (npmRoot.status === 0 && npmRoot.stdout) {
        const u = url(join(npmRoot.stdout.trim(), "@codwen", "standard"));
        if (u) yield u;
    }
}
const __tried = [];
let __ledger = null;
let __ledgerErr = null;
for (const __u of ledgerEngineCandidates()) {
    __tried.push(__u);
    try {
        __ledger = await import(__u);
        break;
    } catch (e) {
        __ledgerErr = e;
    }
}
if (!__ledger)
    throw new Error(
        "tracker-lint: cannot resolve the @codwen/standard ledger engine. Tried:\n  " +
            __tried.join("\n  ") +
            (__ledgerErr ? `\n  last error: ${__ledgerErr.message}` : ""),
    );
const { readLedger, fold, loadRegistry: loadLedgerRegistry, ledgerFile } = __ledger;

const CANONICAL = ["todo", "in-progress", "blocked", "review", "done", "dropped", "deferred"];
const REQUIRED = ["id", "title", "status"];
// Fields the item builder reads by hand. Every OTHER field a mapping declares is
// copied straight through into the item (see the loop in readTrackerFile): the
// schema calls `columns` the map from its field names to this file's physical
// columns, so a field that is both declared and present must survive into the
// index - otherwise a mapping can promise a column no client ever receives.
// vitals declares category and decision, and both were silently dropped here
// until 2026-11-29.
const HANDLED_FIELDS = new Set(["id", "title", "status", "group", "evidence", "notes"]);
// The schema's only two array-valued fields, so a single cell is split on commas.
const ARRAY_FIELDS = new Set(["paths", "deps"]);

// Coverage starts empty and grows only from rows that were actually read, so a
// missing or empty tracker reports zeros instead of being absent from the report.
function emptyCoverage() {
    return { rows: 0, tokens: 0, mapped: 0, unmapped: 0, byToken: {} };
}

// The one-line human rendering of a tracker's coverage, shared by `--root` and
// `--scan` so the two modes cannot describe the same numbers differently.
function coverageLine(t) {
    const c = t.coverage || emptyCoverage();
    const detail = Object.keys(c.byToken)
        .sort()
        .map((k) => `${k === "" ? "(empty)" : k}=${c.byToken[k].rows}`)
        .join(", ");
    return `tracker ${t.id}: ${c.rows} row(s), ${c.tokens} token(s), ${c.mapped} mapped, ${c.unmapped} unmapped${detail ? ` (${detail})` : ""}`;
}

function parseArgs(argv) {
    const out = { root: process.cwd(), json: false, scan: false, all: false, coverage: true, dirs: [] };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (a === "--root") out.root = resolve(argv[++i]);
        else if (a === "--json") out.json = true;
        else if (a === "--scan") out.scan = true;
        else if (a === "--all") out.all = true;
        else if (a === "--coverage") out.coverage = true;
        else if (a === "--no-coverage") out.coverage = false;
        else if (!a.startsWith("--")) out.dirs.push(resolve(a));
    }
    if (out.scan && out.dirs.length === 0 && !out.all) out.dirs.push(resolve(out.root));
    return out;
}

// A real CSV reader. Import-Csv / `-split ','` both pad a short row to the
// header width, which hides the exact defect this exists for (a field pasted
// twice or dropped). This honours quotes and newlines inside a quoted field,
// takes LF and CRLF alike, and remembers the physical line of each record.
function parseCsv(text) {
    const records = [];
    let fields = [];
    let sb = "";
    let inQuotes = false;
    let line = 1;
    let recordLine = 1;
    for (let i = 0; i < text.length; i++) {
        const c = text[i];
        if (inQuotes) {
            if (c === '"') {
                if (text[i + 1] === '"') {
                    sb += '"';
                    i++;
                } else {
                    inQuotes = false;
                }
            } else {
                if (c === "\n") line++;
                sb += c;
            }
            continue;
        }
        if (c === '"') {
            inQuotes = true;
            continue;
        }
        if (c === ",") {
            fields.push(sb);
            sb = "";
            continue;
        }
        if (c === "\r") continue;
        if (c === "\n") {
            fields.push(sb);
            sb = "";
            // A blank line is not a record (RFC 4180), and the canonical
            // generators emit separator lines inside generated files, so
            // counting one as a 1-column record reports phantom arity drift.
            if (fields.some((f) => f.trim() !== "")) records.push({ line: recordLine, fields });
            fields = [];
            line++;
            recordLine = line;
            continue;
        }
        sb += c;
    }
    if (sb.length > 0 || fields.length > 0) {
        fields.push(sb);
        if (fields.some((f) => f.trim() !== "")) records.push({ line: recordLine, fields });
    }
    return records;
}

// A GFM pipe-table reader, for the trackers that are written as markdown rather
// than kept as a spreadsheet. Three things about a real markdown tracker decide
// this shape, all of them measured on titi's docs/TRACKER.md (196 rows):
//   * ONE FILE HOLDS SEVERAL TABLES OF DIFFERENT WIDTHS (a 5-column section
//     table, 4-column ones, a 3-column checklist), so the header and the width
//     are resolved per table - a per-FILE header is what silently mis-reads the
//     second table;
//   * THE GROUPING LIVES IN THE HEADINGS, not in a column: the nearest preceding
//     `##`-or-deeper heading is the row's group, and an H1 (the file's own
//     title) deliberately does not group, so a table before the first section is
//     honestly ungrouped rather than filed under the document title;
//   * CELLS ARE TRIMMED, because the spaces around a markdown cell are syntax.
//     This is the one place the reader is deliberately laxer than the CSV path,
//     where a stray space stays visible as an unmapped token.
// A line is only a table row when it starts with `|`, and a header is only a
// header when the NEXT line is a delimiter row, so a stray pipe in prose is not
// a table and cannot invent columns. `\|` inside a cell is a literal pipe.
function isTableRow(line) {
    const t = line.trim();
    return t.length > 1 && t.startsWith("|");
}

function splitRow(line) {
    let t = line.trim();
    if (t.startsWith("|")) t = t.slice(1);
    if (t.endsWith("|")) t = t.slice(0, -1);
    const cells = [];
    let sb = "";
    for (let i = 0; i < t.length; i++) {
        const c = t[i];
        if (c === "\\" && t[i + 1] === "|") {
            sb += "|";
            i++;
            continue;
        }
        if (c === "|") {
            cells.push(sb.trim());
            sb = "";
            continue;
        }
        sb += c;
    }
    cells.push(sb.trim());
    return cells;
}

function isDelimiterRow(line) {
    if (!isTableRow(line)) return false;
    const cells = splitRow(line);
    return cells.length > 0 && cells.every((c) => /^:?-+:?$/.test(c));
}

function parseMarkdown(text) {
    const out = [];
    const lines = text.split(/\r?\n/);
    let group = "";
    for (let i = 0; i < lines.length; i++) {
        const h = /^(#{1,6})\s+(.*)$/.exec(lines[i]);
        if (h) {
            group = h[1].length >= 2 ? h[2].trim() : "";
            continue;
        }
        if (!isTableRow(lines[i])) continue;
        if (i + 1 >= lines.length || !isDelimiterRow(lines[i + 1])) continue;
        out.push({ line: i + 1, fields: splitRow(lines[i]), header: true });
        // A delimiter row can only ever follow a header, and the header branch
        // just consumed this one, so a data row is never mistaken for a header.
        for (i += 2; i < lines.length && isTableRow(lines[i]); i++)
            out.push({ line: i + 1, fields: splitRow(lines[i]), group });
        i--; // the outer loop advances past the line that ended the table
    }
    return out;
}

// Only a table that carries the mapped id column is a tracker: a markdown file
// is full of other tables, and a column or arity finding about somebody's README
// would drown the real ones. A file whose tables ALL lack the id column reports
// one finding (see readTrackerFile) instead of one per table.
function mdSegments(records, idName) {
    const segs = [];
    let cur = null;
    for (const rec of records) {
        if (rec.header) {
            cur = idName.length && idName.some((n) => rec.fields.includes(n)) ? { header: rec.fields, rows: [] } : null;
            if (cur) segs.push(cur);
            continue;
        }
        if (cur) cur.rows.push(rec);
    }
    return segs;
}

// A CSV file is exactly one table whose first record is the header, so it always
// yields one segment - the same shape the markdown path produces, which is why
// every check below has a single implementation.
function csvSegments(records) {
    return [{ header: records[0].fields.map((s) => s.trim()), rows: records.slice(1) }];
}

// A mapped field may name more than one column. One markdown file can spell the
// same field two ways in two of its tables - titi's tracker calls the title
// column `Item` in its slice tables and `Check` in its reality-check table - and
// without this the second table reads as a missing column. The first name that
// the table's own header carries wins, and the order in the mapping is the
// order of preference.
function namesFor(cols, field) {
    const v = cols[field];
    if (v === undefined || v === null) return [];
    return (Array.isArray(v) ? v : [v]).map(String).filter(Boolean);
}

// A status vocabulary that cannot be written as a finite map: titi spells its
// open states with an argument (`blocked(Apple entitlement request)`,
// `deferred(0.2)`, `done (unbuilt)`, `partial`), so an exact map alone would
// report every one of those as unmapped and the real findings would drown in
// noise. The patterns are declared BY THE REPO in its own mapping, ordered, tried
// only after the exact map misses - so widening a vocabulary stays that repo's
// decision instead of an assumption baked into every reader.
function compileStatusPatterns(def, drift) {
    const out = [];
    for (const p of (def.status && def.status.patterns) || []) {
        const match = p && p.match;
        const status = p && p.status;
        if (!match || typeof match !== "string") {
            drift.push({
                kind: "unmapped-status",
                tracker: def.id,
                ref: "(pattern)",
                detail: "a status pattern has no 'match' regular expression",
            });
            continue;
        }
        if (!CANONICAL.includes(status)) {
            drift.push({
                kind: "unmapped-status",
                tracker: def.id,
                ref: match,
                detail: `status pattern maps to '${status}', not a canonical status`,
            });
            continue;
        }
        try {
            out.push({ re: new RegExp(match), status });
        } catch (e) {
            // An invalid regex is a finding, never a crash: the scan reads every
            // repo on the machine, and one typo in one mapping would otherwise
            // take the whole index down.
            drift.push({
                kind: "unmapped-status",
                tracker: def.id,
                ref: match,
                detail: `status pattern '${match}' is not a valid regular expression: ${e.message}`,
            });
        }
    }
    return out;
}

// The ONE place a raw status cell becomes a canonical status, so an item's
// status, the coverage report and the unmapped-token finding cannot disagree
// about whether a token was mapped.
function mapStatus(raw, statusMap, patterns) {
    if (Object.prototype.hasOwnProperty.call(statusMap, raw)) return statusMap[raw];
    for (const p of patterns) if (p.re.test(raw)) return p.status;
    return undefined;
}

function loadRegistry(root) {
    const p = join(root, ".agentq", "trackers.json");
    if (!existsSync(p)) return { path: p, registry: null };
    return { path: p, registry: JSON.parse(stripBom(readFileSync(p, "utf8"))) };
}

// ONE definition of where the merged index lives, so the reader (`--all` wants
// to know what is already indexed) and the writer (--scan) cannot disagree.
function stateIndexPath() {
    return join(process.env.AGENTQ_HOME || join(homedir(), ".codai", "coord"), "trackers", "index.json");
}

// `--all` means "every repo this machine already knows about, plus any sibling
// that has since gained a mapping" - NOT "$HOME/gh". That guess was wrong on the
// machine this was written for (the repos live on E:, and $HOME/gh did not
// exist) and it failed in the dangerous direction: it scanned one unrelated
// directory, printed "clean", and would have REPLACED a 39-repo index with a
// 1-repo one. The index is the only record of where the repos are, so it is also
// the right source for the list.
//
// A sibling is adopted only when it ALREADY carries a mapping: adopting every
// git directory beside a repo would fill the index with cards for unrelated
// folders, and naming a directory you know is what `--scan <dir>` is for.
function allRoots() {
    const indexPath = stateIndexPath();
    const out = new Set();
    const seenParents = new Set();
    if (existsSync(indexPath)) {
        try {
            const prev = JSON.parse(stripBom(readFileSync(indexPath, "utf8")));
            for (const r of prev.repos || []) {
                // Every root the index has ever carried contributes its PARENT,
                // even one we are about to drop: the directory was named once, so
                // its neighbourhood stays in scope and a sibling that gains a
                // mapping is adopted again instead of being forgotten along with
                // its card.
                if (r.root) seenParents.add(dirname(r.root));
                // Carry forward the repos that actually PARTICIPATE - the ones
                // with trackers. A card that exists only to explain a missing
                // mapping is NOT inherited, because it would be reproduced
                // forever: one audit that named ~/gh would leave 71 "no mapping"
                // cards in the index and make `track status` exit non-zero for
                // every consumer on the machine. Naming a directory with
                // `--scan <dir>` is how you ask for that card.
                if (r.root && (r.trackers || []).length > 0) out.add(r.root);
            }
        } catch {
            // An unreadable index is not a reason to refuse to scan: fall
            // through to the one directory we can still guess.
        }
    }
    const parents = new Set([...[...out].map((p) => dirname(p)), ...seenParents]);
    if (parents.size === 0) {
        const gh = join(homedir(), "gh");
        parents.add(existsSync(gh) ? gh : homedir());
    }
    for (const parent of parents) {
        let children;
        try {
            children = readdirSync(parent, { withFileTypes: true });
        } catch {
            continue; // a parent we cannot read is not a reason to stop
        }
        for (const c of children) {
            if (!c.isDirectory()) continue;
            const dir = join(parent, c.name);
            if (out.has(dir) || existsSync(join(dir, ".agentq", "trackers.json"))) out.add(dir);
        }
    }
    return [...out];
}

// A UTF-8 BOM in the first cell makes the header read as `\ufeffid`, so the
// `id` column is never found and every row looks empty. Strip it once, at the
// read, not in every consumer.
function stripBom(text) {
    return text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

// `idPattern` may be one string or a list. A mapping with several id families (a
// `D-nnn` tracker beside an `F-nnn` one) declares them all, and an id is valid if
// it matches ANY of them. Normalised once, here, so the row check, the unused
// check and the narrative scan all read the same set.
function idPatternList(def) {
    const p = def && def.idPattern;
    if (!p) return [];
    return (Array.isArray(p) ? p : [p]).map(String).filter(Boolean);
}

function readTrackerFile(root, def) {
    const full = join(root, def.file);
    if (!existsSync(full)) {
        return {
            items: [],
            drift: [
                {
                    kind: "missing-file",
                    tracker: def.id,
                    ref: def.file,
                    detail: "declared tracker file does not exist",
                },
            ],
            coverage: emptyCoverage(),
        };
    }
    const text = stripBom(readFileSync(full, "utf8"));
    const isMarkdown =
        String(def.format || "").toLowerCase() === "md" || String(def.format || "").toLowerCase() === "markdown";
    const records = isMarkdown ? parseMarkdown(text) : parseCsv(text);
    const drift = [];
    if (records.length === 0)
        return {
            items: [],
            drift: [{ kind: "arity", tracker: def.id, ref: def.file, detail: "empty file" }],
            coverage: emptyCoverage(),
        };

    const cols = def.columns || {};
    const statusMap = (def.status && def.status.map) || {};
    const patterns = compileStatusPatterns(def, drift);
    const idSrcs = idPatternList(def);
    const idRes = idSrcs.map((s) => new RegExp(s));
    const groupRe = def.groupPattern ? new RegExp(def.groupPattern) : null;

    // One table at a time, each with its own header, column lookup and width: a
    // markdown file may hold several tables of different widths (titi's tracker
    // does), and a per-FILE header is what silently mis-reads the second one. The
    // rows are then flattened into one list, so every check below has a single
    // implementation and cannot disagree about which header a row belongs to.
    const idNames = namesFor(cols, "id");
    const segments = (isMarkdown ? mdSegments : csvSegments)(records, idNames);
    if (segments.length === 0)
        drift.push({
            kind: "missing-column",
            tracker: def.id,
            ref: "id",
            detail: `no table in ${def.file} has a '${idNames.join(" | ") || "(none)"}' column`,
        });
    const rows = [];
    for (const seg of segments) {
        const col = {};
        seg.header.forEach((name, idx) => {
            if (!(name in col)) col[name] = idx;
        });
        for (const f of REQUIRED) {
            const physical = namesFor(cols, f);
            if (physical.length === 0 || !physical.some((n) => n in col)) {
                drift.push({
                    kind: "missing-column",
                    tracker: def.id,
                    ref: f,
                    detail: `field '${f}' maps to column '${physical.join(" | ") || "(none)"}' which is not in the header [${seg.header.join(", ")}]`,
                });
            }
        }
        for (const rec of seg.rows) rows.push({ ...rec, col, width: seg.header.length });
    }

    const seen = new Map();
    const items = [];
    // Coverage is tallied from the SAME raw cell the status lookup uses, in the
    // same loop, so the report cannot drift from what the mapping actually saw.
    const tokenRows = new Map(); // raw status token -> row count
    const mappedTokens = new Set(); // raw status token -> the map or a pattern claimed it
    const firstIdForToken = new Map(); // raw status token -> id of its first row (the finding's ref)

    for (const rec of rows) {
        const f = rec.fields;
        const get = (field) => {
            for (const name of namesFor(cols, field)) {
                const idx = rec.col[name];
                if (idx !== undefined && idx < f.length) return f[idx];
            }
            return "";
        };
        if (f.length !== rec.width) {
            drift.push({
                kind: "arity",
                tracker: def.id,
                ref: `line ${rec.line}`,
                detail: `row has ${f.length} columns, expected ${rec.width} - a field is missing, quoted or pasted twice`,
            });
        }
        const id = get("id");
        const rawStatus = get("status");
        if (!id) {
            drift.push({ kind: "duplicate-id", tracker: def.id, ref: `line ${rec.line}`, detail: "empty id" });
            continue;
        }
        if (seen.has(id))
            drift.push({
                kind: "duplicate-id",
                tracker: def.id,
                ref: id,
                detail: `first seen at line ${seen.get(id)}`,
            });
        else seen.set(id, rec.line);
        if (idRes.length && !idRes.some((re) => re.test(id)))
            drift.push({
                kind: "bad-id-shape",
                tracker: def.id,
                ref: id,
                detail: `does not match ${idSrcs.join(" | ")}`,
            });
        // A markdown row's group is its section heading (there is no group
        // column there); a CSV row's is the mapped column. Both are checked
        // against the same groupPattern.
        const group = rec.group !== undefined ? rec.group : get("group");
        if (groupRe && group && !groupRe.test(group))
            drift.push({
                kind: "bad-id-shape",
                tracker: def.id,
                ref: id,
                detail: `group '${group}' does not match ${def.groupPattern}`,
            });
        const status = mapStatus(rawStatus, statusMap, patterns);
        tokenRows.set(rawStatus, (tokenRows.get(rawStatus) || 0) + 1);
        if (status !== undefined) mappedTokens.add(rawStatus);
        if (!firstIdForToken.has(rawStatus)) firstIdForToken.set(rawStatus, id);

        const item = { id, title: get("title"), status: status ?? rawStatus };
        if (group) item.group = group;
        const evidence = get("evidence");
        if (evidence) item.evidence = evidence;
        const notes = get("notes");
        if (notes) item.notes = notes;
        for (const key of Object.keys(cols)) {
            if (HANDLED_FIELDS.has(key)) continue;
            const value = get(key);
            if (!value) continue;
            item[key] = ARRAY_FIELDS.has(key)
                ? value
                      .split(",")
                      .map((s) => s.trim())
                      .filter(Boolean)
                : value;
        }
        items.push(item);
    }

    // One finding per DISTINCT unmapped token, not one per row: an unmapped
    // status is one decision to make whether it appears in one row or five
    // hundred, and the row count keeps the size of that decision visible. ref is
    // the first row that carried the token, so the finding still points at a real
    // row.
    for (const [token, count] of tokenRows) {
        if (mappedTokens.has(token)) continue;
        drift.push({
            kind: "unmapped-status",
            tracker: def.id,
            ref: firstIdForToken.get(token),
            detail:
                count === 1
                    ? `status '${token}' has no mapping; map it to one of ${CANONICAL.join(", ")}`
                    : `status '${token}' has no mapping in ${count} rows; map it to one of ${CANONICAL.join(", ")}`,
        });
    }

    if (def.status && def.status.map) {
        for (const [native, canonical] of Object.entries(def.status.map)) {
            if (!CANONICAL.includes(canonical))
                drift.push({
                    kind: "unmapped-status",
                    tracker: def.id,
                    ref: native,
                    detail: `maps to '${canonical}', not a canonical status`,
                });
        }
    }

    // A declared idPattern that matches no row at all is a silent lie: the
    // mapping claims a shape the file does not use, so every consumer that
    // trusts it reads the wrong ids (or none). Only meaningful when the tracker
    // has rows; an empty file is a different, already-reported problem.
    if (items.length > 0) {
        for (let i = 0; i < idRes.length; i++) {
            if (!items.some((it) => idRes[i].test(it.id)))
                drift.push({
                    kind: "id-pattern-unused",
                    tracker: def.id,
                    ref: idSrcs[i],
                    detail: `idPattern '${idSrcs[i]}' matches none of the ${items.length} id row(s) in ${def.file}`,
                });
        }
    }

    const byToken = {};
    for (const [token, count] of tokenRows) {
        byToken[token] = { rows: count, mapped: mappedTokens.has(token) };
    }
    const tokens = tokenRows.size;
    const mapped = Object.values(byToken).filter((t) => t.mapped).length;

    return { items, drift, coverage: { rows: items.length, tokens, mapped, unmapped: tokens - mapped, byToken } };
}

function narrativeDrift(root, registry, ids) {
    const drift = [];
    // Only a token shaped exactly like some tracker's id vocabulary can be a
    // dangling reference; free-form prose tokens (D1, F30, Stage-0) are not ids
    // and flagging them would drown the real finding.
    const shapes = (registry.trackers || []).flatMap((t) => idPatternList(t)).map((p) => new RegExp(p));
    if (shapes.length === 0) return drift;
    for (const rel of registry.narrative || []) {
        const full = join(root, rel);
        if (!existsSync(full)) continue;
        const text = stripBom(readFileSync(full, "utf8"));
        for (const m of text.matchAll(/\b([A-Z]{1,4}-\d{1,4})\b/g)) {
            const ref = m[1];
            if (!ids.has(ref) && shapes.some((re) => re.test(ref))) {
                drift.push({
                    kind: "dangling-narrative-ref",
                    tracker: rel,
                    ref,
                    detail: "referenced id has no row in any tracker",
                });
            }
        }
    }
    return drift;
}

function gitInfo(root) {
    try {
        const head = readFileSync(join(root, ".git", "HEAD"), "utf8").trim();
        if (head.startsWith("ref: ")) {
            const branch = head.slice(5).trim();
            const refPath = join(root, ".git", ...branch.split("/"));
            const sha = existsSync(refPath) ? readFileSync(refPath, "utf8").trim() : "";
            return { branch, head: sha.slice(0, 12) };
        }
        return { branch: "(detached)", head: head.slice(0, 12) };
    } catch {
        return null;
    }
}

// Fold every ledger a repo declares in `.agentq/ledgers.json` into items, using
// the ONE engine the writer folds with (readLedger + fold), so a reader cannot
// derive a different state. Read ALONGSIDE the CSV/Markdown trackers, never
// instead of them: both arrays ride the same index entry. A repo with no ledger
// registry yields an empty list - most repos still carry only a tracker file.
function scanLedgers(root) {
    const ledgers = [];
    for (const def of loadLedgerRegistry(root).ledgers || []) {
        const { records, findings: readFindings } = readLedger(ledgerFile(root, def));
        const { items, findings: foldFindings } = fold(records);
        const countsByStatus = {};
        for (const it of items) countsByStatus[it.status] = (countsByStatus[it.status] || 0) + 1;
        // A torn write or a hand edit is REPORTED here, never silently dropped
        // (the engine's own contract). It stays on the ledger entry: `drift` is
        // the CSV/Markdown tracker contract and keeps its shape.
        ledgers.push({
            id: def.id,
            kind: def.kind,
            path: def.path,
            countsByStatus,
            items,
            findings: [...readFindings, ...foldFindings],
        });
    }
    return ledgers;
}

// Exported so track.mjs can reuse the EXACT drift computation (not a fork of it)
// to tell whether a repo's definition agrees with the index it wrote.
export function scanRepo(root) {
    const { registry } = loadRegistry(root);
    const ledgers = scanLedgers(root);
    // A repo participates when it declares a tracker mapping OR a ledger: the
    // ledger did not replace the CSV/Markdown path, so the two are read together.
    if (!registry && ledgers.length === 0) return null;
    const repo = registry?.repo || basename(root);
    const allIds = new Set();
    const trackers = [];
    const drift = [];
    for (const def of registry?.trackers || []) {
        const { items, drift: d, coverage } = readTrackerFile(root, def);
        items.forEach((it) => allIds.add(it.id));
        drift.push(...d);
        const countsByStatus = {};
        for (const it of items) countsByStatus[it.status] = (countsByStatus[it.status] || 0) + 1;
        trackers.push({ id: def.id, file: def.file, countsByStatus, coverage, items });
    }
    if (registry) drift.push(...narrativeDrift(root, registry, allIds));
    // rootIssue is written here too, so every indexed entry carries the same
    // health evidence a `track status` reads: a tracker registry means
    // `.agentq/trackers.json` exists (no issue), and a repo indexed only by a
    // ledger is not the "mapping missing at root" case.
    return {
        repo,
        root,
        git: gitInfo(root),
        rootIssue: registry ? rootIssueFor(root) : null,
        trackers,
        ledgers,
        drift,
    };
}

// The CLI entrypoint, callable from a test or from another tool. It RETURNS the
// exit code instead of calling process.exit, so importing this module (track.mjs
// reuses scanRepo for `track drift`) never terminates the importing process.
export function main(argv) {
    const args = parseArgs(argv);

    if (!args.scan) {
        const entry = scanRepo(args.root);
        if (!entry) {
            console.error(`no .agentq/trackers.json or .agentq/ledgers.json under ${args.root}`);
            return 2;
        }
        if (args.json) {
            console.log(JSON.stringify(entry, null, 2));
        } else {
            const total = entry.trackers.reduce((n, t) => n + t.items.length, 0);
            const byStatus = {};
            for (const t of entry.trackers)
                for (const [s, n] of Object.entries(t.countsByStatus)) byStatus[s] = (byStatus[s] || 0) + n;
            console.log(
                `${entry.repo}: ${total} item(s) in ${entry.trackers.length} tracker(s) - ${Object.entries(byStatus)
                    .map(([s, n]) => `${s} ${n}`)
                    .join(", ")}`,
            );
            if (args.coverage) for (const t of entry.trackers) console.log(coverageLine(t));
            for (const d of entry.drift) console.log(`drift: [${d.kind}] ${d.tracker} ${d.ref} - ${d.detail}`);
        }
        return Math.min(entry.drift.length, 255);
    }

    // --scan: find repos and write one merged index.
    let dirs = args.dirs;
    if (args.all) {
        // Additive: an explicit --scan <dir> alongside --all is honoured, not
        // silently overridden.
        dirs = [...new Set([...dirs, ...allRoots()])];
    }
    const repos = [];
    let findings = 0;
    for (const d of dirs) {
        const entry = scanRepo(d);
        if (entry) {
            repos.push(entry);
            findings += entry.drift.length;
            continue;
        }
        // A root with no mapping is not silently dropped: record WHY, so a
        // consumer sees an explained card ("the mapping is on origin/main only")
        // instead of no card at all. Only a directory that is actually a git
        // repository is recorded - a scratch folder is not a repo - so this
        // cannot turn ~/gh's working directories into phantom entries.
        const issue = rootIssueFor(d);
        if (issue && existsSync(join(d, ".git")))
            repos.push({ repo: basename(d), root: d, git: gitInfo(d), rootIssue: issue, trackers: [], drift: [] });
    }
    const index = { version: 1, generatedAt: new Date().toISOString(), repos };
    const outPath = stateIndexPath();
    try {
        // First scan on a machine has no index directory yet; the tool owns it.
        mkdirSync(dirname(outPath), { recursive: true });
        writeFileSync(outPath, JSON.stringify(index, null, 2));
    } catch (e) {
        console.error(`could not write ${outPath}: ${e.message}`);
    }
    if (args.json) {
        console.log(JSON.stringify(index, null, 2));
    } else {
        console.log(`scanned ${repos.length} repo(s) -> ${outPath}`);
        for (const r of repos) {
            const total = r.trackers.reduce((n, t) => n + t.items.length, 0);
            const issue = r.rootIssue ? `  [${r.rootIssue}]` : "";
            console.log(`  ${r.repo}: ${total} item(s), ${r.drift.length} drift finding(s)${issue}`);
            const ledgerItems = (r.ledgers || []).reduce((n, l) => n + l.items.length, 0);
            if (ledgerItems) console.log(`    ledgers: ${ledgerItems} item(s) in ${r.ledgers.length} ledger(s)`);
            if (args.coverage && r.trackers.length) {
                let rows = 0;
                let tokens = 0;
                let mapped = 0;
                let unmapped = 0;
                for (const t of r.trackers) {
                    const c = t.coverage || emptyCoverage();
                    rows += c.rows;
                    tokens += c.tokens;
                    mapped += c.mapped;
                    unmapped += c.unmapped;
                }
                console.log(`    coverage: ${rows} row(s), ${tokens} token(s), ${mapped} mapped, ${unmapped} unmapped`);
            }
        }
        console.log(findings === 0 ? "tracker-lint: clean" : `tracker-lint: ${findings} finding(s)`);
    }
    return Math.min(findings, 255);
}

if (import.meta.filename && process.argv[1] && resolve(process.argv[1]) === resolve(import.meta.filename)) {
    process.exit(main(process.argv.slice(2)));
}
