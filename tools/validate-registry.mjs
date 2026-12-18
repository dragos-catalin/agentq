#!/usr/bin/env node
// validate-registry — check every `.agentq/trackers.json` against spec/tracker.schema.json.
//
// WHY THIS EXISTS. The schema was written before it had any consumer, which made it
// decoration: a schema nobody validates against always "passes". This tool is the
// consumer. It is deliberately dependency-free (the whole tools/ tree runs on any OS
// in any clone, per track.mjs's own rule), so it is a SMALL validator for exactly the
// JSON-Schema keywords this schema uses - not a general one.
//
// FAIL CLOSED on an unimplemented keyword. A validator that meets `anyOf` and ignores
// it reports "valid" for a document it never checked; that is the same class of defect
// as a test that asserts a value against itself. So an unknown keyword aborts with a
// non-zero code and names the keyword, rather than skipping it. Adding a keyword to the
// schema therefore means teaching the validator in the same change (schema and validator
// move together, by design).
//
// WHICH SUB-SCHEMA. The schema's ROOT `$ref` points at `#/$defs/trackerItem` - so
// `spec/tracker.schema.json` validates ONE tracker ITEM, which is what a row reader
// wants. A registry is `#/$defs/trackerRegistry`. This tool selects the registry
// sub-schema by default (`--def <name>` overrides), so "the schema is valid" and "the
// registries are valid" are two different, separately-provable statements.
//
// Usage:
//   node validate-registry.mjs [--root <dir>] [--def trackerRegistry] [--json]
//   node validate-registry.mjs --all <dir> [<dir> ...]     # every child that has a registry
//   node validate-registry.mjs --all --roots <file>        # parents from a machine-roots JSON
//   node validate-registry.mjs --all --items              # validate every ITEM, not the registry
//
// Exit code = number of INVALID registries (capped at 255); 0 = every registry matches
// the schema AND every DECLARED root in the roots file exists. A declared root that is absent is a
// finding in its own right: a root that moved or was renamed used to look exactly like a fleet with
// nothing in it (the `--scan --all` failure). Read-only.

import { readFileSync, existsSync, readdirSync, statSync } from "node:fs";
import { join, dirname, resolve, basename } from "node:path";
import { fileURLToPath } from "node:url";
// `--items` validates what the index carries, so it uses the very reader that writes the index.
// Nothing here re-implements a scan; importing it is what keeps the two from disagreeing.
import { scanRepo } from "./tracker-lint.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const DEFAULT_SCHEMA = join(HERE, "..", "spec", "tracker.schema.json");
const DEFAULT_ROOTS = join(HERE, "..", "spec", "machine-roots.json");

// The keywords this validator implements. Anything else in a schema node is a hard
// error (see the header). Meta keywords carry no assertion, so they are listed as
// known-and-ignored rather than "supported".
const ASSERTIONS = new Set([
    "type",
    "enum",
    "const",
    "minLength",
    "maxLength",
    "pattern",
    "minItems",
    "maxItems",
    "properties",
    "required",
    "additionalProperties",
    "items",
    "$ref",
    "format",
    "anyOf",
    "oneOf",
    "allOf",
]);
const META = new Set([
    "$schema",
    "$id",
    "$comment",
    "title",
    "description",
    "default",
    "examples",
    "deprecated",
    "$defs",
    "definitions",
]);

function typeOf(v) {
    if (v === null) return "null";
    if (Array.isArray(v)) return "array";
    if (Number.isInteger(v)) return "integer";
    return typeof v; // "string" | "number" | "boolean" | "object"
}

function matchesType(v, t) {
    switch (t) {
        case "integer":
            return Number.isInteger(v);
        case "number":
            return typeof v === "number" && Number.isFinite(v);
        case "object":
            return v !== null && typeof v === "object" && !Array.isArray(v);
        default:
            return typeOf(v) === t;
    }
}

// Resolve a local JSON pointer ($ref must be "#/..." - a network ref is refused, so a
// schema can never quietly fetch a different document than the one in the repo).
function resolveRef(root, ref) {
    if (typeof ref !== "string" || !ref.startsWith("#/")) {
        throw new Error(`unsupported $ref '${ref}' (only '#/...' local pointers are implemented)`);
    }
    let node = root;
    for (const rawTok of ref.slice(2).split("/")) {
        const tok = rawTok.replace(/~1/g, "/").replace(/~0/g, "~");
        if (node === null || typeof node !== "object" || !(tok in node))
            throw new Error(`$ref '${ref}' does not resolve`);
        node = node[tok];
    }
    return node;
}

// Validate `value` against `schema`. Returns a list of "path: message" strings.
function validate(root, schema, value, path, errors) {
    if (schema === true || schema === undefined) return;
    if (schema === false) {
        errors.push(`${path || "$"}: schema forbids any value here`);
        return;
    }
    if (schema === null || typeof schema !== "object" || Array.isArray(schema)) {
        throw new Error(`schema node at ${path || "$"} is not an object`);
    }
    for (const key of Object.keys(schema)) {
        if (!ASSERTIONS.has(key) && !META.has(key)) {
            throw new Error(
                `validator does not implement keyword '${key}' (at ${path || "$"}); teach validate-registry.mjs before relying on this schema`,
            );
        }
    }

    if ("$ref" in schema) {
        validate(root, resolveRef(root, schema.$ref), value, path, errors);
        return;
    }

    // Combinators. `anyOf` is what the schema uses for a column map that may be a plain string
    // OR an object, so it is not optional here. Each branch is tried on its own error list: a
    // branch that passes wins and its errors are dropped, and only the FIRST error of each
    // failing branch is reported (a branch's full error list for the same defect is noise).
    for (const [kw, need] of [
        ["anyOf", 1],
        ["oneOf", 1],
        ["allOf", null],
    ]) {
        if (!(kw in schema)) continue;
        if (!Array.isArray(schema[kw])) throw new Error(`'${kw}' at ${path || "$"} is not an array`);
        const branchErrors = schema[kw].map((sub) => {
            const e = [];
            validate(root, sub, value, path, e);
            return e;
        });
        if (kw === "allOf") {
            for (const e of branchErrors) errors.push(...e);
            continue;
        }
        const passing = branchErrors.filter((e) => e.length === 0).length;
        if (kw === "anyOf" && passing < 1) {
            errors.push(`${path || "$"}: does not match anyOf -> ${branchErrors.map((e) => e[0]).join(" | ")}`);
        }
        if (kw === "oneOf" && passing !== 1) {
            errors.push(`${path || "$"}: matches ${passing} of the oneOf branches (exactly ${need} required)`);
        }
    }

    if ("type" in schema) {
        const want = Array.isArray(schema.type) ? schema.type : [schema.type];
        if (!want.some((t) => matchesType(value, t))) {
            errors.push(`${path || "$"}: expected ${want.join(" | ")}, got ${typeOf(value)}`);
            return; // further checks would be noise on the wrong type
        }
    }
    if ("const" in schema && value !== schema.const) {
        errors.push(
            `${path || "$"}: expected the constant ${JSON.stringify(schema.const)}, got ${JSON.stringify(value)}`,
        );
    }
    if ("enum" in schema && !schema.enum.some((e) => e === value)) {
        errors.push(`${path || "$"}: ${JSON.stringify(value)} is not one of ${JSON.stringify(schema.enum)}`);
    }
    if ("format" in schema && typeof value === "string" && schema.format === "date-time") {
        // Shape check only: a String that parses as a date. Not a calendar proof.
        if (Number.isNaN(Date.parse(value))) errors.push(`${path || "$"}: '${value}' is not an ISO date-time`);
    }
    if (typeof value === "string") {
        if ("minLength" in schema && value.length < schema.minLength)
            errors.push(`${path || "$"}: shorter than minLength ${schema.minLength}`);
        if ("maxLength" in schema && value.length > schema.maxLength)
            errors.push(`${path || "$"}: longer than maxLength ${schema.maxLength}`);
        if ("pattern" in schema && !new RegExp(schema.pattern).test(value))
            errors.push(`${path || "$"}: '${value}' does not match /${schema.pattern}/`);
    }

    if (Array.isArray(value)) {
        if ("minItems" in schema && value.length < schema.minItems)
            errors.push(`${path || "$"}: fewer than minItems ${schema.minItems}`);
        if ("maxItems" in schema && value.length > schema.maxItems)
            errors.push(`${path || "$"}: more than maxItems ${schema.maxItems}`);
        if ("items" in schema) value.forEach((v, i) => validate(root, schema.items, v, `${path}[${i}]`, errors));
    }

    if (value !== null && typeof value === "object" && !Array.isArray(value)) {
        if (Array.isArray(schema.required)) {
            for (const r of schema.required) {
                if (!(r in value)) errors.push(`${path || "$"}: missing required property '${r}'`);
            }
        }
        const props = schema.properties || {};
        if (schema.additionalProperties === false) {
            for (const k of Object.keys(value)) {
                if (!(k in props)) errors.push(`${path || "$"}: unexpected property '${k}'`);
            }
        }
        for (const [k, sub] of Object.entries(props)) {
            if (k in value) validate(root, sub, value[k], path ? `${path}.${k}` : k, errors);
        }
        // additionalProperties as a SCHEMA applies to the props not named in `properties`.
        if (schema.additionalProperties && typeof schema.additionalProperties === "object") {
            for (const k of Object.keys(value)) {
                if (!(k in props))
                    validate(root, schema.additionalProperties, value[k], path ? `${path}.${k}` : k, errors);
            }
        }
    }
}

function registryPath(root) {
    return join(root, ".agentq", "trackers.json");
}

function childDirs(parent) {
    let entries;
    try {
        entries = readdirSync(parent, { withFileTypes: true });
    } catch {
        return [];
    }
    return entries.filter((e) => e.isDirectory()).map((e) => resolve(join(parent, e.name)));
}

function parseArgs(argv) {
    const out = {
        root: process.cwd(),
        def: "trackerRegistry",
        json: false,
        all: false,
        items: false,
        dirs: [],
        rootsFile: null,
        schema: DEFAULT_SCHEMA,
    };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (a === "--root") out.root = resolve(argv[++i]);
        else if (a === "--def") out.def = argv[++i];
        else if (a === "--schema") out.schema = resolve(argv[++i]);
        else if (a === "--all") out.all = true;
        else if (a === "--items") out.items = true;
        else if (a === "--roots") out.rootsFile = resolve(argv[++i]);
        else if (a === "--json") out.json = true;
        else if (!a.startsWith("--")) out.dirs.push(resolve(a));
    }
    return out;
}

export function main(argv, io = console) {
    const args = parseArgs(argv);
    const schemaDoc = JSON.parse(readFileSync(args.schema, "utf8"));
    const sub = schemaDoc.$defs?.[args.def];
    if (!sub) {
        io.error(`no '#/$defs/${args.def}' in ${args.schema}`);
        return 2;
    }

    // Which registries to check.
    let candidates = [];
    // The roots the caller DECLARED (never the discovered children), so a root that is not there
    // can be reported. A declared root that is missing used to be indistinguishable from a root
    // with no registries: `--scan --all` resolved `$HOME/gh`, found nothing and reported 0 repos
    // while 38 registries sat under E:\gh. A root that moves must fail loudly.
    let declared = [];
    if (args.all) {
        let roots = args.dirs;
        if (roots.length === 0) {
            const file = args.rootsFile || DEFAULT_ROOTS;
            const doc = JSON.parse(readFileSync(file, "utf8"));
            // `repos` names exact roots outside every declared parent (a repo under
            // E:\GitHub, where the other 54 children carry no registry); a parent
            // cannot stand in for it without walking all of them.
            roots = [...(doc.parents || []).map((p) => resolve(p)), ...(doc.repos || []).map((r) => resolve(r))];
        }
        declared = roots;
        for (const parent of roots) {
            // The parent may BE a repo, or hold repos as children (the usual case).
            if (existsSync(registryPath(parent))) candidates.push(parent);
            candidates.push(...childDirs(parent));
        }
    } else {
        candidates = args.dirs.length ? args.dirs : [args.root];
    }
    // A declared root may also arrive as a child of a declared parent (and `repos` exists precisely
    // to name one that is outside every parent), so the same directory can be offered twice - once
    // per path. De-duplicate by resolved path, or "checked N" counts one repo twice.
    candidates = [...new Set(candidates.map((c) => resolve(c)))];
    const missingRoots = declared.filter((p) => !existsSync(p));

    if (args.items) return validateItems(schemaDoc, io, args, candidates, missingRoots);

    const results = [];
    for (const dir of candidates) {
        const file = registryPath(dir);
        if (!existsSync(file)) continue;
        let errors = [];
        try {
            const doc = JSON.parse(readFileSync(file, "utf8"));
            validate(schemaDoc, sub, doc, "", errors);
        } catch (e) {
            errors = [`threw: ${e.message}`];
        }
        results.push({ repo: basename(dir), root: dir, ok: errors.length === 0, errors });
    }

    const bad = results.filter((r) => !r.ok);
    // A missing declared root is a finding in its own right: silence there is how an empty scan
    // looked healthy. It is reported separately from an invalid registry because the fix differs
    // (edit spec/machine-roots.json vs edit the registry).
    for (const p of missingRoots) io.log(`  MISSING ROOT ${p}: declared but not present on this machine`);
    if (args.json) {
        io.log(
            JSON.stringify(
                { schema: args.schema, def: args.def, checked: results.length, invalid: bad.length, results },
                null,
                2,
            ),
        );
    } else {
        io.log(`validate-registry: ${results.length} registry(ies) against #/$defs/${args.def}`);
        for (const r of results) {
            if (r.ok) continue;
            io.log(`  INVALID ${r.repo}:`);
            for (const e of r.errors) io.log(`    ${e}`);
        }
        io.log(
            bad.length === 0 && missingRoots.length === 0
                ? `OK: every registry matches the schema`
                : `FAIL: ${bad.length} invalid registry(ies), ${missingRoots.length} missing declared root(s)`,
        );
    }
    return Math.min(bad.length + missingRoots.length, 255);
}

// `--items`: validate the ITEMS, not the registries. The schema's ROOT `$ref` is
// `#/$defs/trackerItem`, so the document the schema describes as a whole - one row - had no consumer
// at all until this mode: items were only ever checked indirectly, by the registry that declares how
// to read them. `scanRepo` is imported rather than re-implemented, so what is validated is exactly
// what the index carries.
function validateItems(schemaDoc, io, args, candidates, missingRoots) {
    const itemSchema = schemaDoc.$defs?.trackerItem;
    if (!itemSchema) {
        io.error(`no '#/$defs/trackerItem' in ${args.schema}`);
        return 2;
    }
    const results = [];
    for (const dir of candidates) {
        let entry;
        try {
            entry = scanRepo(dir);
        } catch (e) {
            results.push({
                repo: basename(dir),
                root: dir,
                ok: false,
                checked: 0,
                invalid: 0,
                errors: [`threw: ${e.message}`],
            });
            continue;
        }
        if (!entry) continue;
        let errors = [];
        let checked = 0;
        for (const t of entry.trackers) {
            for (const item of t.items || []) {
                checked++;
                const e = [];
                validate(schemaDoc, itemSchema, item, `${t.id}/${item?.id ?? "?"}`, e);
                if (e.length) errors.push(...e.slice(0, 2));
            }
        }
        results.push({ repo: entry.repo, root: dir, ok: errors.length === 0, checked, errors });
    }
    const bad = results.filter((r) => !r.ok);
    const total = results.reduce((n, r) => n + r.checked, 0);
    if (args.json) {
        io.log(
            JSON.stringify(
                {
                    schema: args.schema,
                    def: "trackerItem",
                    mode: "items",
                    repos: results.length,
                    items: total,
                    invalid: bad.length,
                    results,
                },
                null,
                2,
            ),
        );
    } else {
        io.log(`validate-registry --items: ${total} item(s) in ${results.length} repo(s) against #/$defs/trackerItem`);
        for (const r of results) {
            if (r.ok) continue;
            io.log(`  INVALID ${r.repo} (${r.errors.length} finding(s)):`);
            for (const e of r.errors.slice(0, 10)) io.log(`    ${e}`);
        }
        for (const p of missingRoots) io.log(`  MISSING ROOT ${p}: declared but not present on this machine`);
        io.log(
            bad.length === 0 && missingRoots.length === 0
                ? `OK: every item matches the schema`
                : `FAIL: ${bad.length} repo(s) with invalid item(s), ${missingRoots.length} missing declared root(s)`,
        );
    }
    return Math.min(bad.length + missingRoots.length, 255);
}

// Run only when invoked, so a test can import main() without exiting the runner.
if (process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url))) {
    process.exitCode = main(process.argv.slice(2));
}
