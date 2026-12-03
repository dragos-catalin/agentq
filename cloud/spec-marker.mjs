// The one rule the runner needs in order to tell an abandoned queue entry from a real job (2026-12-03).
//
// Why it exists: the runner DELETES a spec at the instant it claims it, so an entry no runner ever
// claimed survives indefinitely. Without this marker the next workspace VM to boot picks it up and runs
// a job whose client has already given up - on a stale sha, contradicting the "no result" row that
// client already wrote into the repository's ledger. Measured: job 20261126-081241-fda408 was left in
// exactly that state, and from the outside it is indistinguishable from a job that never existed.
//
// It lives in its own module rather than inline in `runner-agent.mjs` so it can be tested without
// importing the runner, which starts the agent on import.

/**
 * True when the client retired this spec before any runner claimed it.
 *
 * Tolerant by design: anything that is not readable JSON carrying the marker is treated as a REAL job,
 * so a parse accident can never make work disappear silently. The fail-safe direction is always "run it".
 *
 * @param {unknown} raw the queue object's body, as read from the bucket
 * @returns {boolean}
 */
export function isAbandonedSpec(raw) {
    if (raw === null || raw === undefined) return false;
    try {
        const spec = JSON.parse(raw.toString());
        return Boolean(spec && typeof spec === "object" && spec.abandonedAt);
    } catch {
        return false;
    }
}
