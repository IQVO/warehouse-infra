# ADR 0017: The Agent Router grants CORS to the web origin

## Status

Accepted (2026-12-05, requested by the owner). Amends ADR 0014 (its consequence "A2A consumers are agents, not
browsers").

## Context

ADR 0014 moved every A2A route to the Agent Router and dropped Kong's CORS plugin from them, because no browser
called an agent. iqvo-assets-control now has an Agent console (its ADR 0014): the owner decided that the browser
itself is the A2A client, so the page at `http://localhost` sends JSON-RPC to `http://localhost:8010/api/a2a/<context>`,
another origin. Without CORS the browser refuses every call. A relay in a backend was weighed and rejected by the
owner: it would make the registry an outbound A2A client of every context.

## Decision

1. One `SecurityPolicy` (`agent-router-cors`, `terraform/10-platform/agent-router.tf`) targets the `agent-router`
   Gateway with `cors`: origin `local.web_origin` (the web gateway's origin, the same single origin Kong grants via
   `_platform.yaml` `kongPlugins.cors.origin`), methods GET/POST/OPTIONS, the A2A 1.0 client headers
   (`content-type`, `a2a-version`, `a2a-extensions`, `x-a2a-extensions`), no credentials, 10 minute preflight cache.
2. It sits on the Gateway, not on one route: every agent the console lists is reachable the same way, and a new
   context needs no change here.
3. `iqvo-assets-control` enables its `a2a` component and sets `web.config.a2aBaseUrl` to the Agent Router's
   localhost edge; its chart adds that origin to the UI's CSP `connect-src`.

## Consequences

- Any page served from the web origin can call any agent, write skills included. That matches the fleet's
  no-auth posture (REST through Kong is already callable from that origin); the console gates L3, L4 and
  undeclared skills behind a confirmation, which is a client-side guard, not an access control.
- MCP routes share the Gateway, so the policy applies to them too; the MCP session headers are not allowed, so
  browsers still cannot hold an MCP session (none needs to).
- Rollback: remove the `agent_router_cors` resource; the console then reports every agent unreachable.
