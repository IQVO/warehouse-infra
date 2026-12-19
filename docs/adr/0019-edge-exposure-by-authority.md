# ADR 0019: The Agent Router exposes of each MCP server only the tools that need no confirmation

## Status

Proposed (2026-12-06). Decides the mechanism of phase 3 of the Agentic coordination model
(warehouse-docs `docs/architecture/agentic-coordination.md`, "Edge exposure"); the generator half
landed there as PR #214 (`docs/architecture/agent-edge-policy.json`). Not implemented yet (2026-12-18): no `MCPRoute` or `GatewayConfig` exists, and the pilot
context yard-management has `mcp.enabled: false` since #196 (capacity), so the pilot needs it back on or another
context. Amends ADR 0015 decision 3
for the MCP routes: an MCP server's public route becomes an `MCPRoute`, not an `HTTPRoute`.

## Context

ADR 0015 moved the MCP routes to the Agent Router Gateway as plain chart HTTPRoutes
(`/api/mcp/<context>` rewritten to `/mcp`). An HTTPRoute cannot see the JSON-RPC body, so the
edge forwards every tool a server offers, L3 and L4 writes included; the human confirmation lives
in the client (AS-1), and nothing at the edge stops an external agent from calling a write tool.

Verified from the pinned charts, not from memory:

- `ai-gateway-crds-helm` 1.3.0 (`terraform/10-platform/variables.tf` pins it) ships `MCPRoute`
  (`aigateway.envoyproxy.io/v1alpha1`): `path`, `parentRefs`, `hostnames`, `headers`,
  `backendRefs[]` with `name`, `port` (required for a Service), `path` (default `/mcp`), and
  `toolSelector` with `include`, `includeRegex`, `exclude`, `excludeRegex`: "filters the tools
  exposed by this MCP server". It also ships `GatewayConfig` (`extProc`, `forwardProxy`,
  `globalLLMRequestCosts`).
- `GatewayConfig` "provides configuration for the AI Gateway external processor container that is
  deployed alongside the Gateway. A GatewayConfig is referenced by a Gateway via the annotation".
  Tool filtering runs in that external processor: an `MCPRoute` on a Gateway without one is not
  enforced.
- `ai-gateway-helm` 1.3.0 configures MCP proxy sessions (`mcp.sessionEncryption`: a seed derives
  the session key; the chart warns that the default seed is insecure).
- Today no `GatewayConfig`, no `MCPRoute` and no AI object exist: the `agent-router` GatewayClass
  carries an `EnvoyProxy` (`agent-router-proxy-config`) and the Gateway serves A2A and MCP over
  plain HTTPRoutes. The `agent_router` namespace and the extension-server FQDN are already
  wired for the controller (`agent-router.tf`).

The generated policy is the allowlist: `agent-edge-policy.json` holds, per MCP server, the public
path and the tools whose confirmation is `none` (166 tools over 40 servers on 2026-12-05); L3, L4
and unclassified tools are absent from it.

## Decision

1. One `MCPRoute` per context on the `agent-router` Gateway, public path unchanged
   (`/api/mcp/<context>`), one `backendRefs` entry to the context's `<ctx>-mcp` Service, and a
   `toolSelector.include` equal to the server's list in `agent-edge-policy.json`. An empty list
   exposes nothing. No `securityPolicy` is set: endpoints stay unauthenticated (the 2026-09-11
   revert stands).
2. A `GatewayConfig` with the external processor is added in the `agent_router` layer and the
   `agent-router` Gateway references it by annotation, so the processor is deployed alongside the
   Gateway's proxy. The processor sits in the request path of everything that Gateway serves,
   A2A included; the pilot (decision 5) proves that A2A traffic is unchanged before any MCP route
   moves.
3. An `MCPRoute` replaces the chart's MCP `HTTPRoute` for the same path: the chart's `mcp-route.yaml`
   renders an `MCPRoute` when the platform anchor says so, so no context ever has two routes for
   one path. The allowlist is NOT hand-written in a chart: infra renders it from the committed
   `agent-edge-policy.json` (pinned copy, refreshed like any producer contract) the way
   `_platform.yaml` supplies the anchors fleet-wide.
4. MCP session encryption gets a real seed (a Kubernetes Secret the Terraform layer creates,
   never a value in git); the chart's default seed is not accepted on the shared edge.
5. Rollout, in order: (a) GatewayConfig + annotation, probe A2A and MCP unchanged; (b) pilot on
   `yard-management` (it has L3 tools: `request_move`, `place_hold`, ...), its HTTPRoute replaced
   by the MCPRoute; (c) the conformance probe (`scripts/mcp-conformance-2026-07-28.py --base
   http://localhost:8010/api/mcp`) grows a per-authority check: the L3 tools are absent from
   `tools/list` at the edge and a `tools/call` of one is refused, while in-cluster
   (`<ctx>-mcp.warehouse-systems.svc:8090/mcp`) the full surface still answers; (d) the rest of
   the fleet, one wave, each context's HTTPRoute and MCPRoute moving in the same sync. Rollback of
   one context is deleting its MCPRoute and re-enabling its HTTPRoute.

## Consequences

- An external agent can inform and recommend through the edge and can never be offered a write;
   the human-confirmed act slices stay in-cluster (ADR 0015's in-cluster rule is unchanged).
- The Agent Router's data plane gains the AI gateway processor for all its traffic; latency and
  failure behaviour of A2A through it are measured in step (a) before any MCP route depends on it.
- A tool tagged L3 later leaves the edge at the next policy refresh without an infra edit: the
  allowlist is generated from the catalogue, and the catalogue check owns its truth.
- The stateless 2026-07-28 MCP handshake through an MCPRoute (session semantics, `MCP-Method`
  header, `_meta`) must be re-proven in the pilot; the conformance probe is the gate, as in
  ADR 0015.
- `agent-edge-policy.json` becomes a producer contract of warehouse-infra: a pinned copy with a
  drift check, like the pinned specs in the consumer repositories.
