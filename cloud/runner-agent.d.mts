/** Types for `runner-agent.mjs` (the devcloud runner), for the tests that drive it through runOnce. */
export interface QueueItem {
    name: string;
    generation?: string | number;
}
/** Where the runner reads and writes every object, keyed by bucket object name: the job bucket or a directory. */
export interface Transport {
    readonly kind: "gcs" | "fs";
    readonly root?: string;
    list(prefix: string): Promise<QueueItem[]>;
    get(key: string): Promise<Buffer | null>;
    put(key: string, body: string | Uint8Array, type?: string): Promise<unknown>;
    del(key: string): Promise<unknown>;
    claim(item: QueueItem): Promise<boolean>;
    create(key: string, body: string | Uint8Array, type?: string): Promise<boolean>;
}
export interface RunOnceOptions {
    work?: string;
    jobs?: string;
    tmp?: string;
    name?: string;
    ws?: string;
    cleanKeep?: string[];
    /** How often a running job polls jobs/<id>/cancel, in ms (default 5000). */
    cancelPollMs?: number;
    /** How often jobs/<id>/alive is refreshed, in seconds (default 10, env DEVCLOUD_ALIVE_SEC). */
    aliveSec?: number;
}
export interface RunOnceOutcome {
    state: "empty" | "retired" | "lost" | "ran";
    id?: string;
    exit?: number;
}
/** The filesystem transport: queue/, claimed/ and jobs/<id>/... under one root (spec/job.md). */
export declare function fsTransport(root: string): Transport & { readonly kind: "fs"; readonly root: string };
/** One pass of the runner against a transport: retire, or claim + run + publish one queued job. */
export declare function runOnce(transport: Transport, opts?: RunOnceOptions): Promise<RunOnceOutcome>;
/** Spec versions this runner executes; anything else is refused with exit 64. */
export declare const SPEC_VERSIONS: readonly number[];
/** Body of the GCP STS token exchange (Azure managed-identity JWT -> federated GCP token). */
export declare function stsExchangeBody(
    audience: string,
    subjectToken: string,
): {
    audience: string;
    grantType: string;
    requestedTokenType: string;
    scope: string;
    subjectTokenType: string;
    subjectToken: string;
};
/** Azure IMDS managed-identity token URL for one resource (client_id = the user-assigned identity). */
export declare function imdsTokenUrl(resource: string, clientId?: string): string;
/** ARM DELETE of a resource group (an ephemeral Azure node removes its own group when idle). */
export declare function armDeleteGroupUrl(subscription: string, resourceGroup: string): string;
/** Hard lifetime of an Azure node in hours: a positive number, else 12. */
export declare function azureMaxHours(v: unknown): number;
