/** Types for `spec-marker.mjs`, which the runner imports as plain ESM JavaScript. */
export declare function isAbandonedSpec(raw: unknown): boolean;
/** True when the client cancelled the job (`jobs/<id>/cancel` exists), queued or running. */
export declare function isCancelledJob(raw: unknown): boolean;
