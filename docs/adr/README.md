# Architecture Decision Records

Every decision record of `warehouse-infra`, in number order. The **Status**
column is copied from each ADR's own `## Status` section, which is the
ground truth. ADR bodies are not edited after acceptance: a later decision
amends or supersedes an earlier one with its own ADR
([ADR 0001](0001-record-architecture-decisions.md)).

| ADR | Title | Status (from the ADR body) |
| --- | --- | --- |
| [0001](0001-record-architecture-decisions.md) | Record architecture decisions in `docs/adr/` | Accepted (2026-10-17) |
| [0002](0002-application-delivery-boundary.md) | Application delivery boundary: Terraform owns the platform, Helm and ArgoCD own the applications | Accepted (2026-10-17). Amended by ADR 0003 (D6). Phases 1 to 5 merged (phase 2 by ADR 0004; phase 3: values in `helm-values/`, two-source Applications; phase 4 by ADR 0005; phase 5 by ADR 0006); phase 6 merged (ADR 0007 in four steps; the live state moved by one migration, ADR 0008) |
| [0003](0003-per-application-terraform-state.md) | Each application gets its own Terraform state | Accepted (2026-10-17). Amends ADR 0002 D6; implemented by ADR 0002 phase 6 (2026-10-18) |
| [0004](0004-one-application-registry.md) | Every application is registered through one module and one registry | Accepted (2026-10-17). Implements ADR 0002 phase 2; renames the module to `modules/application`. State moves recorded; image-hash follow-up done; decision 4 ended by ADR 0005 |
| [0005](0005-database-provisioning-by-jobs.md) | Application roles and databases are provisioned by Jobs, and the platform names no application | Accepted (2026-10-18). Implements ADR 0002 D4 (phase 4) |
| [0006](0006-declarative-gateway-api.md) | The Gateway API objects are `kubectl_manifest` resources, and the CRD bundle is vendored | Accepted (2026-10-18). Implements ADR 0002 D5 (phase 5). The vendored CRD bundle is superseded by ADR 0011 (k3s ships the CRDs) |
| [0007](0007-state-split-in-four-steps.md) | The state split lands in four steps, and the registry is a data file | Accepted (2026-10-18). Implements ADR 0002 D6 and ADR 0003; all four steps done; live state moved 2026-10-18 (ADR 0008) |
| [0008](0008-one-migration-for-the-layers.md) | One migration moves the live state into all three layers | Accepted (2026-10-18). Amends ADR 0007 decisions 2 and 4; run on the live state 2026-10-18 |
| [0009](0009-network-fulfillment-live-against-in-cluster-network.md) | network-fulfillment runs live against the in-cluster retail network | Accepted (2026-12-18, owner). Proposed 2026-10-24. Replaces the "stub permanently" comment in `helm-values/network-fulfillment.yaml`; the flip is merged (`networkMode: live`) |
| [0010](0010-adopt-the-fleet-rest-api-guideline.md) | Adopt the fleet REST API guideline | Accepted (2026-11-02). Seed script and values comment follow the renamed routes |
| [0011](0011-deploy-to-an-existing-k3s-from-ghcr.md) | Deploy to an existing k3s cluster, with images from ghcr.io | Accepted (2026-11-08). k3s is the only deploy target (kind banned); images come from GitHub (publish-images, pinned) |
| [0012](0012-agent-adapters-share-one-pod-per-context.md) | Agent adapters share one pod per context | Accepted (2026-11-21). Capacity step 3: optional `agents.colocate` (mcp + a2a in one `<ctx>-agents` pod); D1-D4 decided by the owner (shared fate, release every repo, RollingUpdate, pin then flip); the selector check guards it; pilot asrs-control |
| [0013](0013-agent-router-platform-component.md) | Agent Router (Envoy AI Gateway) is a Terraform-managed platform component | Accepted (2026-11-25). Three `helm_release`s in `10-platform` (Envoy Gateway v1.10.0 + Agent Router v1.3.0), pinned per ADR 0011; coexists with Kong by GatewayClass; Gateways/routes/credentials are per-use-case application config |
| [0014](0014-a2a-exposed-through-agent-router.md) | A2A traffic is exposed through the Agent Router, not Kong | Accepted (2026-11-26). `eg` GatewayClass + shared `agent-router` Gateway in `10-platform`; the `_platform.yaml` a2a anchor moves the whole fleet's A2A edge; api/reports stay on Kong (MCP moved by ADR 0015); supersedes the 2026-10-13 chart comment for a2a routes. Amended by ADR 0017 (CORS for the web origin) |
| [0015](0015-mcp-exposed-through-agent-router.md) | MCP traffic is exposed through the Agent Router, not Kong | Accepted (2026-11-26). The `_platform.yaml` mcp anchor joins the a2a anchor on the `agent-router` Gateway; Terraform preconditions check the REST/agent split; charts drop the Kong annotation on MCP/A2A routes; amends ADR 0014 decision 4 |
| [0016](0016-istiod-and-kiali-on.md) | istiod and Kiali are deployed again | Accepted (2026-12-05). `deploy_istio` and `deploy_kiali` default to true; sidecars stay off; Kiali reached at `localhost:20001` via `scripts/k3s-edges.sh`; amends ADR 0011 decision 4(a) |
| [0017](0017-agent-router-cors-for-the-web-origin.md) | The Agent Router grants CORS to the web origin | Accepted (2026-12-05). One SecurityPolicy on the `agent-router` Gateway for `local.web_origin`, for iqvo-assets-control's Agent console (app ADR 0014); amends ADR 0014 |
| [0018](0018-deploy-version-rule-scope.md) | The deploy-a-released-version rule covers the artifacts, not the Terraform source | Accepted (2026-12-06). Closes #322. Images, Helm charts and providers must exist upstream; `tf.sh apply` records the source commit in a `provenance:` line. |
| [0019](0019-edge-exposure-by-authority.md) | The Agent Router exposes of each MCP server only the tools that need no confirmation | Accepted (2026-12-18, owner). One `MCPRoute` per context with a `toolSelector.include` from the pinned `agent-edge-policy.json`, a `GatewayConfig` so the processor is deployed alongside the Gateway, a Terraform-owned session seed. Built and merged, OFF (`deploy_agent_edge_processor`, `mcp_edge_policy`); not applied: the pilot on yard-management waits for the owner's apply. |

## Adding an ADR

1. Take the next free number (check this table and open pull requests).
2. Create `NNNN-kebab-case-title.md` with this skeleton:

   ```markdown
   # ADR NNNN: <title>

   ## Status

   Proposed | Accepted (YYYY-MM-DD)

   ## Context

   ## Decision

   ## Consequences
   ```

3. Add a row to the table above in the same pull request.
4. If the ADR replaces or changes an earlier one, set the earlier ADR's
   Status line to `Superseded by ADR NNNN` or `Amended by ADR NNNN` and
   update its row here.

## Decisions recorded before this log

Older decisions are still prose. An ADR that changes one of them cites it
and points it at the ADR (ADR 0001, decision 6):

- `README.md`: "Where the manifests live", "Deploying a new bounded context
  (GitOps via ArgoCD)", "Design notes".
- [`docs/exposure/localhost-edge-topology.md`](../exposure/localhost-edge-topology.md):
  Nginx `:80` for assets and Kong `:8000` for APIs, never chained.
- [`docs/scalability/pgbouncer-connection-pooling.md`](../scalability/pgbouncer-connection-pooling.md):
  PgBouncer in transaction mode in front of every OLTP database.

## Disclaimer

This project is a domain-driven design study. It is not associated with, endorsed by or affiliated with any company, and it uses no company's code, data, logos or trademarks. All names, figures and examples are illustrative or synthetic.
