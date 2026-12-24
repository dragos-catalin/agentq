import { describe, expect, it } from "vitest";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { armDeleteGroupUrl, azureMaxHours, imdsTokenUrl, stsExchangeBody } from "../cloud/runner-agent.mjs";

// Ephemeral Azure nodes (2026-12-24): the runner reaches GCS through a keyless Azure -> GCP federation and
// deletes its own resource group when idle. These pin the exact wire shapes the live exchange was verified
// with (STS accepted an Entra v1 token, iss sts.windows.net/<tenant>/, aud api://<app>), and the delivery
// of the Azure path in the Linux bootstrap.
const here = path.dirname(fileURLToPath(import.meta.url));
const read = (p: string): string => fs.readFileSync(path.join(here, "..", p), "utf8").replace(/\r\n/g, "\n");

describe("azure node: federation and self-delete shapes", () => {
    it("asks STS for a cloud-platform access token in exchange for the managed-identity JWT", () => {
        const b = stsExchangeBody(
            "//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/p/providers/t-x",
            "eyJ.a.b",
        );
        expect(b.grantType).toBe("urn:ietf:params:oauth:grant-type:token-exchange");
        expect(b.subjectTokenType).toBe("urn:ietf:params:oauth:token-type:jwt");
        expect(b.requestedTokenType).toBe("urn:ietf:params:oauth:token-type:access_token");
        expect(b.scope).toBe("https://www.googleapis.com/auth/cloud-platform");
        expect(b.audience).toContain("/workloadIdentityPools/p/providers/t-x");
        expect(b.subjectToken).toBe("eyJ.a.b");
    });

    it("requests the managed-identity token for the user-assigned identity, encoded", () => {
        const u = new URL(
            imdsTokenUrl("api://8954bccd-d417-4af7-aa8d-e98d0dcc2103", "392c0363-db55-435c-9988-cbb45666d263"),
        );
        expect(u.host).toBe("169.254.169.254");
        expect(u.searchParams.get("resource")).toBe("api://8954bccd-d417-4af7-aa8d-e98d0dcc2103");
        expect(u.searchParams.get("client_id")).toBe("392c0363-db55-435c-9988-cbb45666d263");
        expect(u.searchParams.get("api-version")).toBe("2018-02-01");
        expect(new URL(imdsTokenUrl("https://management.azure.com/")).searchParams.has("client_id")).toBe(false);
    });

    it("deletes exactly its own resource group", () => {
        expect(armDeleteGroupUrl("sub-1", "dc-codai-z1")).toBe(
            "https://management.azure.com/subscriptions/sub-1/resourcegroups/dc-codai-z1?api-version=2021-04-01",
        );
    });

    it("never lets a junk or missing max-hours switch the hard lifetime off", () => {
        expect(azureMaxHours("6")).toBe(6);
        for (const v of ["", "0", "-3", "abc", undefined, null]) expect(azureMaxHours(v)).toBe(12);
    });
});

describe("azure node: the Linux bootstrap delivers the Azure path", () => {
    const sh = read("cloud/workspace-startup.sh");
    it("reads attributes from the cloud-init files before the GCE metadata server", () => {
        expect(sh).toMatch(/md\(\) \{[^\n]*\/etc\/devcloud\/attrs\/\$1/);
    });
    it("gets the GitHub secret with a federated token on Azure, not the GCE metadata token", () => {
        expect(sh).toContain("gcp_token");
        expect(sh).toContain("sts.googleapis.com/v1/token");
    });
    it("installs the hard-lifetime timer on Azure nodes", () => {
        expect(sh).toContain("runner-agent.mjs --ttl-check");
        expect(sh).toContain("devcloud-ttl.timer");
    });
});
