# devcloud on Azure — the ephemeral pool

Owner decision 2026-12-24: Azure carries **only disposable capacity**. An Azure subscription can turn read-only or
Disabled at any time (every subscription of the estate went `ReadOnlyDisabledSubscription` on 2026-11-19/20), and
from then on nothing in it can be changed. So nothing stateful lives there. The queue, bundles, results and
secrets stay in GCP (`gs://dragos-devcloud-devcloud-jobs`, Secret Manager in `dragos-devcloud`). An Azure node is
a plain build VM that deletes its own resource group when it goes idle. Losing a subscription loses capacity,
never data.

- **Dedicated subscriptions only**, on the **Programoria LTD / KDWN** billing profile. A subscription holding
  anything else is refused at enrollment (`--Force` overrides). The four production subscriptions (Codwen,
  "Azure subscription", "Subscription 1", KDWN02) are on a hard exclusion list.
- **Quotas are never raised.** Placement uses what each subscription × region already has free (a new
  subscription has 10 cores per region, 10 per VM family and 3 spot cores: one 8-vCPU node per region).
- **Any number of accounts and tenants.** One multi-tenant app does every automated call. Linking another
  tenant takes one admin consent, and lending it a subscription takes one role assignment.

## Moving parts

| Piece                                                                                                   | Where                                                                                                                  |
| ------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| estate tool (identities, tenants, enroll, survey, discover, new-subscription, delete-node, sweep, tick) | `ps/devcloud/azure-estate.ps1` (+ shared `azure-common.ps1`)                                                           |
| one node                                                                                                | `ps/devcloud/az-provision.ps1`                                                                                         |
| the node itself                                                                                         | `cloud/runner-agent.mjs` + `cloud/workspace-startup.sh` (provider-aware: same runner as a GCE lane)                    |
| client                                                                                                  | `ps/bin/agentq-cloud.ps1` (an Azure member is never woken, healed or suspended; its state is its heartbeat)            |
| autoscaler                                                                                              | `ps/devcloud/devcloud-autoscale.ps1` (`burstTargets` entry `{ "provider": "azure", "stems": [...] }`)                  |
| machine state                                                                                           | `~/.codai/coord/azure/estate.json` (tenants, enrolled subscriptions, their identity and cells)                         |
| policy                                                                                                  | config `azureEstate` (defaults in `Get-EstatePolicy`: tenant, billing scope, regions, sizes, exclusions)               |
| suites                                                                                                  | `ps/tests/test-azure-estate.ps1`, `ps/tests/test-agentq-cloud-azure.ps1`, Azure cases in `test-devcloud-autoscale.ps1` |

Identities (created once by `azure-estate.ps1 identity -Apply`, run with the owner's `az login`):

- `devcloud@programoria.com`: a plain member user with no directory role, for people and the portal. Its
  password is in Secret Manager `dragos-devcloud/azure-devcloud-user-password`. Register MFA before any
  interactive use.
- `codwen-devcloud`: a multi-tenant app with a service principal and a certificate. appId
  `8954bccd-d417-4af7-aa8d-e98d0dcc2103`, identifier URI `api://<appId>`. The certificate is at
  `~/.codai/azure/codwen-devcloud.pem` (owner-only ACL), with a copy in
  `dragos-devcloud/azure-codwen-devcloud-cert`. It is valid for 2 years: renew it with
  `az ad app credential reset --id <appId> --create-cert --years 2 --append`, then replace both copies. The app
  signs in with its own `AZURE_CONFIG_DIR` (`~/.codai/azure/cli-app`), so the owner's `az` context is never
  touched.
- Both hold the billing role "Azure subscription creator" on the KDWN invoice section.

The bridge to GCP is keyless:

1. The node's user-assigned identity `id-devcloud-runner` (one per subscription, in the locked group
   `rg-devcloud-core`) gets an Entra token for `api://<appId>`.
2. GCP STS exchanges it through the workload identity pool `azure-devcloud`. There is one provider
   `t-<tenant8>` per tenant, because the issuer differs per tenant.
3. `iamcredentials` mints a `devcloud-ws@dragos-devcloud` access token.

The IAM binding names each identity by its object id, so no other principal of the tenant gets anything.

## Node lifecycle and the four cleanups

`az-provision.ps1` creates everything in `dc-<ws>`: the VM `ws-<ws>`, its disk, NIC, public IP, an NSG with **no**
inbound rule, and a VNet. Deleting the group leaves nothing behind. cloud-init writes the attributes to
`/etc/devcloud/attrs/<key>`, using the same keys the GCE metadata carries, including `runner-agent` and
`spec-marker`. It then runs the lane bootstrap. The node's identity has Contributor on its own group only.

1. **Idle self-delete** (runner): after `devcloud-idle-min` (15) with an empty queue, the runner writes the
   heartbeat `deleting` and deletes its group through ARM.
2. **TTL** (`devcloud-ttl.timer`, every 10 min): past `devcloud-max-hours` (12), the node deletes itself whatever
   it is doing.
3. **Auto-shutdown** (Azure DevTestLab schedule, in the group): Azure deallocates the VM one hour past the TTL.
   This works even when neither the VM nor this machine can act.
4. **Janitor + sweep**:
   - The autoscaler's `-All` pass deletes the group of a registered member that announced its deletion or went
     silent, then deregisters it.
   - `azure-estate.ps1 sweep` deletes any `dc-*` group that nobody accounts for: unregistered for more than
     30 min, or older than its own `devcloud-max-hours` tag + 2 h.

Measured E2E on 2026-12-24 (kdwn / swedencentral / Standard_D8s_v6):

- create: 72 s
- cloud-init done (pwsh toolchain): 165 s after boot
- first heartbeat through federation, and job `20261224-024406-b36c11`: exit 0, attribution verified, 11.4 s
  end to end
- idle self-delete at exactly 15 min; group gone about 5 min later

## Adding capacity

Everything below is idempotent. Without `-Apply`, it prints what it would do.

**A new subscription in the home tenant, billed to KDWN** (the app is its creator, hence its Owner):

```powershell
pwsh -NoProfile -File ps/devcloud/azure-estate.ps1 new-subscription -Name kdwn-dc-03 -Apply
```

It creates the alias on the KDWN invoice section, then enrolls the subscription:

- providers registered
- `rg-devcloud-core` with its lock
- `id-devcloud-runner`
- the WIF binding
- a survey of the cells

**A subscription created by hand in the home tenant (portal):**

```powershell
pwsh -NoProfile -File ps/devcloud/azure-estate.ps1 enroll -Subscription <id> -Apply
```

The owner's `az login` grants Owner to the app and to devcloud@. Everything after that runs as the app.

**Another Azure account or tenant**: once, in that tenant:

1. A Global Administrator opens the consent link that
   `azure-estate.ps1 link-tenant -Tenant <tenant id or domain>` prints, and accepts. This creates the app's
   service principal there.
2. For every subscription to lend (dedicated, nothing else in it), grant the app Owner:
   `az role assignment create --assignee 8954bccd-d417-4af7-aa8d-e98d0dcc2103 --role Owner --scope /subscriptions/<id>`.

Then, here:

```powershell
pwsh -NoProfile -File ps/devcloud/azure-estate.ps1 link-tenant -Tenant <tenant> -Apply   # records the tenant
pwsh -NoProfile -File ps/devcloud/azure-estate.ps1 discover -Apply                     # or wait for the tick
```

**The tick does it unattended.** Every `azureEstateTickMin` (15 min), the autoscaler's janitor pass runs
`azure-estate.ps1 tick -Apply`. It does three things:

- `discover` enrolls every subscription the app can see in a linked tenant, which creates its resources.
- `discover` marks a subscription that turned Disabled or read-only, or became unreachable, as unusable. Its
  cells disappear and placement stops using it.
- `sweep` deletes orphan groups.

A frozen autoscaler (`cloudAutoscale.enabled=false`) skips the tick too.

## Using it

- **Bursts**: list a target in `cloudAutoscale.burstTargets`, e.g.
  `{ "provider": "azure", "stems": ["agentq-lx", "frontiers", "watch-faces"] }`. Put it first if the small lanes
  should prefer Azure. A spawn there:
  - calls `az-provision.ps1`, which picks the enrolled subscription × region with a free slot and re-checks the
    live quota;
  - registers the node with `provider: azure`, `resourceGroup`, `tenant`, `size` and `createdAt`;
  - adds it to every repo list holding the group.

  The toolchains are the group primary's `devcloud-toolchains` plus `python-uv`. codai stays on the 32-vCPU GCE
  cells.

- **By hand**: `az-provision.ps1 -Name <ws> [-Subscription s -Region r -Size z] [-Toolchains a,b] [-Stem s] -Register -Apply`.
  It needs the cost ticket (`~/.codai/dev-vm-approval.json`, any live entry), like `dev-vm-provision.ps1`.
- **Read**:
  - `azure-estate.ps1 status`, `survey`
  - `agentq-cloud.ps1 -Ws <ws> -Status`
  - the autoscaler's group documents. An Azure node reads PROVISIONING / RUNNING / DELETED / STALE.

## Traps (measured)

- **`az.cmd` re-parses arguments through cmd** inside an `IF EXIST (...)` block. An unquoted `)` in an argument
  closes the block, so `--query length(@)` died with "... was unexpected at this time". The tools call the CLI's
  own `python.exe -IBm azure.cli`. Do the same in ad-hoc commands, or quote the query with a space inside.
- **A billing role assignment** returns `AuthorizationFailed` on PUT, even for the invoice-section owner. The
  working form is `POST <scope>/createBillingRoleAssignment` (api 2024-04-01) with a flat body.
- **v6 sizes have no SCSI controller**: `--disk-controller-type NVMe` (az-provision adds it for `*_v6`).
- **A new identifier URI** takes about a minute to propagate (`AADSTS500011` until then).
- **Spot is unusable on a fresh subscription** (3 low-priority cores per region < 8). Nodes are regular priority.
- **Custom data is capped at 64 KiB** (decoded). The runner travels gzip + base64; a node's cloud-init is about
  51 KB.
