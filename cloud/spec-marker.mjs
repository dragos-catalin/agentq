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

/**
 * True when the client CANCELLED this job after it was queued or after it was claimed (2026-12-15).
 *
 * Why a second marker rather than reusing `abandonedAt`: the two mean different things and travel
 * different paths. `abandonedAt` is written INTO the spec, so it only exists while the spec does - and
 * the runner deletes the spec the instant it claims it, which is exactly when a cancellable job is most
 * expensive. A cancel therefore lives in its OWN object, `jobs/<id>/cancel`, which the runner can read
 * both before claiming (a queued job) and while the job runs (kill the process tree).
 *
 * Measured 2026-12-15: `jobs.ps1 kill` stopped only the LOCAL waiter; the remote run kept holding the
 * workspace for another 25 min and the next land queued behind it. A local kill that leaves the work
 * running is not a kill.
 *
 * The body is best-effort: ANY object at that key means "stop", because the only thing that reads it is
 * a process about to be terminated, and the client has already recorded why.
 *
 * @param {unknown} raw the `jobs/<id>/cancel` object's body, or null when it does not exist
 * @returns {boolean}
 */
export function isCancelledJob(raw) {
    if (raw === null || raw === undefined) return false;
    const s = raw.toString().trim();
    return s.length > 0;
}
