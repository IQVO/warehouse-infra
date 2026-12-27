# warehouse-infra

Kubernetes deployment of the `warehouse-systems` bounded contexts onto an
**existing k3s cluster** (kube context `k3s-multipass`, two arm64 nodes): **PostgreSQL**,
**Kafka**, **Istio**, the observability stack, **Kong** (north-south API gateway) and an
**Nginx web gateway** (the product UI), all brought up by `./scripts/up.sh`: three Terraform
layers (cluster, platform, one state per application), applied in order.

> **kind is banned (ADR 0011).** Every deploy targets k3s, and every deployed image must
> already exist on GitHub: it is built by the `publish-images` workflow and pinned in
> `terraform/targets/k3s.images.yaml`. Nothing is built or side-loaded locally, and this
> repo never changes the machines (no SSH, no sysctl, no node configuration): Terraform only
> talks to the Kubernetes API.

There is no cloud load balancer and nothing is published on the nodes. The fleet is
unauthenticated, so both gateways are ClusterIP Services that `scripts/k3s-edges.sh`
bridges to `127.0.0.1` with `kubectl port-forward`.

The product has **two independent host-facing edges**, and neither proxies to
the other:

```
http://localhost        ->  Nginx web gateway  ->  console shell + /mfes/<context>/ remotes + /catalog/ (EventCatalog) + /assets-control/ (IQVO Assets Control UI)
http://localhost:8000   ->  Kong               ->  /api/<context> REST APIs
http://localhost:8010   ->  Agent Router       ->  /api/mcp/<context> MCP servers, /api/a2a/<context> A2A agents
```

Kong never serves HTML/CSS/JavaScript; the web gateway never proxies an API. REST goes
through Kong, MCP and A2A through the Agent Router (Envoy Gateway; ADR 0014, ADR 0015).
Both bind to `127.0.0.1` only, because every REST and MCP endpoint here is
currently unauthenticated. The rationale, the rejected alternatives and the
consequences (CORS becomes load-bearing) are in
[docs/exposure/localhost-edge-topology.md](docs/exposure/localhost-edge-topology.md).
`scripts/test-exposure-policy.sh` asserts the separation against the live
cluster.

---

## Disclaimer

This project is a domain-driven design study. It is not associated with,
endorsed by or affiliated with any company, and it uses no company's code,
data, logos or trademarks. All names, figures and examples are illustrative
or synthetic.

## Architecture

```
                    WORKSTATION (macOS / Linux)
   open http://localhost            (UI, via the Nginx web gateway)
   curl http://localhost:8000/api/inventory-storage/healthz
                          │
                          │  scripts/k3s-edges.sh: kubectl port-forward,
                          │  bound to 127.0.0.1 only
                          ▼
  ┌───────────────────────────────────────────────────────────────────────┐
  │  k3s cluster "k3s-multipass"   (server + agent, arm64; 110 pods/node)  │
  │                                                                       │
  │   ns: kong                                                            │
  │   ┌─────────────────────────────────────────────┐                     │
  │   │  Kong Gateway (DB-less)  +  Kong Ingress     │                     │
  │   │  Controller, one pod, two containers         │                     │
  │   │  Service type ClusterIP                      │                     │
  │   └───────────────────┬─────────────────────────┘                     │
  │                       │  Gateway API HTTPRoutes, strip-path            │
  │                       ▼                                               │
  │   ns: warehouse-systems     [ istio-injection=disabled ]               │
  │   ┌───────────────────────────────────────────────────────────────┐   │
  │   │  the fleet's applications (one ArgoCD Application each),       │   │
  │   │  images from ghcr.io/iqvo/warehouse-infra at pinned tags       │   │
  │   └───────────────────────────────┬───────────────────────────────┘   │
  │                                   │  DATABASE_URL                     │
  │                                   ▼                                   │
  │   ns: warehouse-data                                                  │
  │   ┌───────────────────────────────────────────────────────────────┐   │
  │   │  postgres + pgbouncer (one release; one role and database per  │   │
  │   │  application, created by a Job: see "Databases")               │   │
  │   └───────────────────────────────────────────────────────────────┘   │
  │                                                                       │
  │   ns: istio-system   istiod + Kiali (no sidecars, ADR 0016)        │
  │   ns: argocd         lean ArgoCD (no Dex, notifications, ApplicationSet) │
  └───────────────────────────────────────────────────────────────────────┘
```

Kong sits outside the application namespace and proxies into it. There are no Istio
sidecars (`istio-injection=disabled`, ADR 0011): on a stock node
`fs.inotify.max_user_instances` is 128, a host setting this repo may not change, and
sidecars crash around 50 pods. The mesh has no `PeerAuthentication` or
`AuthorizationPolicy`, so the applications run the same without them.

---

## Ports & hosts reference

Nothing is published on the k3s nodes (ADR 0011): every Service is ClusterIP, and the
only host ports are the ones `scripts/k3s-edges.sh` binds on `127.0.0.1` with
`kubectl port-forward`. Each edge port is a number in that script (override one with
`EDGE_<NAME>_PORT`), not a cluster setting, so changing it is a restart of the script,
not an apply.

This section is the port-level map (which workstation port reaches which Service). For
the path-level API route table (Kong's `/api/<context>` prefixes) see "Route table"
below.

### Workstation ports (`scripts/k3s-edges.sh`, all bound to `127.0.0.1`)

| Local URL / port                  | Backing Service                           | What it is |
|-----------------------------------|--------------------------------------------|------------|
| `http://localhost` (`:80`)        | `web-gateway` (`warehouse-systems`)        | **Product UI** — Nginx web gateway: console shell + `/mfes/<context>/` remotes |
| `http://localhost/catalog/` (`:80`) | `web-gateway` -> `ecosystem` (`warehouse-systems`) | **EventCatalog** — architecture catalog at `/catalog/` (base-prefixed SSG, bytes only) |
| `http://localhost/assets-control/` (`:80`) | `web-gateway` -> `iqvo-assets-control-frontend` (`warehouse-systems`) | **IQVO Assets Control** — the design-time architecture map's standalone UI (apps.yaml `web_path`, bytes only; its API goes through Kong) |
| `http://localhost:8000`           | `kong-kong-proxy` (`kong`)                 | **Product API** — Kong HTTP proxy, `/api/<context>/*` (REST only) |
| `http://localhost:8010`           | `envoy-agent-router-*` (`envoy-gateway-system`) | **Agent edge** — Agent Router (Envoy Gateway): MCP at `/api/mcp/<context>`, A2A at `/api/a2a/<context>`; CORS for the web origin, used by the Assets Control Agent console (ADR 0017) |
| `http://localhost:3000`           | `grafana` (`observability`)                | Grafana (`admin` / `var.grafana_admin_password`, default `admin`) |
| `http://localhost:3000/explore` (Loki datasource) | `grafana` (`observability`) | **Loki UI** — Loki has no UI of its own; query logs with LogQL in Grafana Explore, or the "Warehouse — Logs overview" dashboard |
| `http://localhost:16686`          | `jaeger` (`observability`)                 | Jaeger query UI |
| `http://localhost:9090`           | `prometheus-server` (`observability`)      | Prometheus UI |
| `http://localhost:20001`          | `kiali` (`istio-system`)                   | Kiali service-mesh UI |

Port 80 is privileged: the script re-runs itself under `sudo` (one password prompt) and
the forwards still bind `127.0.0.1` only. The UI has to stay on `:80`: Kong's CORS origin
(`helm-values/_platform.yaml`) and `storefront.localhost` are fixed to it.

Every REST/MCP endpoint in this fleet is currently unauthenticated (fleet auth was rolled
out then fully reverted 2026-09-11), so nothing may be reachable from the local network:
that is why the edges are loopback port-forwards and not NodePorts.

**Kafka has no host-reachable listener.** Host-side clients (e2e-tests, a local `go run`)
use `kubectl -n warehouse-systems port-forward svc/kafka 9092:9092` and the broker's
in-cluster advertised addresses, or run inside the cluster.

**ArgoCD has no edge at all**, by deliberate design — it sits outside both product edges
and is reached only via `kubectl port-forward svc/argocd-server -n argocd 8080:443`. See
"ArgoCD" below.

**Kong Manager** (`kong-kong-manager`) is a ClusterIP Service nothing forwards. It exists
only because the `kong/kong` chart always creates it; reach it with `kubectl port-forward`
if you ever need Kong's admin UI.

### In-cluster-only ports (ClusterIP — not forwarded by `scripts/k3s-edges.sh`, reached via `kubectl port-forward` or from inside the cluster)

Every bounded-context service's OLTP pod listens on container port `8080`
(`cmd/*/main.go` defaults `HTTP_ADDR` to `":8080"`; every Dockerfile
`EXPOSE`s 8080), fronted by a `ClusterIP` Service on port `80`:

| Service (`warehouse-systems` ns)         | Service port → target | What it is |
|--------------------------------------------|------------------------|------------|
| `<service>` (16 of: order-management, inventory-storage, wes-work-planning, fulfillment-execution, workforce-management, facility-layout, labor-performance, process-path-management, warehouse-planning, product-master, inbound-receiving, slotting-optimization, pick-face-replenishment, task-interleaving, returns-processing, exception-management) | `80 → 8080` | OLTP REST API, routed by Kong — except returns-processing and exception-management, whose charts render no `gatewayApi` HTTPRoute yet (ClusterIP only; see their paragraph below) |
| `amr-fleet-control`, `amr-fleet-control-mcp`, `amr-fleet-control-a2a` | `80 → 8080`, `8090 → 8090`, `8093 → 8093` | WCS VDA 5050 master control (plan WCS-03): OLTP REST API routed by Kong, plus its read-only MCP server and A2A agent, both served by the one `amr-fleet-control-agents` pod (`agents.colocate`, ADR 0012); MQTT to `mosquitto:1883` beside equipment-emulator |
| `material-flow-control`, `material-flow-control-mcp`, `material-flow-control-a2a` | `80 → 8080`, `8090 → 8090`, `8093 → 8093` | WCS material flow controller (plan WCS-04): OLTP REST API routed by Kong (relationship 1, `POST /transport-requests`), plus its read-only MCP server and A2A agent, both served by the one `material-flow-control-agents` pod (`agents.colocate`, ADR 0012); consumes `warehouse.asrs-control.events` and `warehouse.amr-fleet-control.events`, calls asrs-control and amr-fleet-control over HTTP |
| `iqvo-assets-control`, `iqvo-assets-control-mcp`, `iqvo-assets-control-frontend` | `80 → 8080`, `8090 → 8090`, `80 → 8080` | Platform: the design-time architecture registry and map (reads the fleet's contracts from GitHub, never the cluster): REST API + import worker routed by Kong, its read-only MCP server on the Agent Router, and its standalone UI served by the web gateway at `/assets-control/`; Postgres only, no Kafka |
| `equipment-management` | `80 → 8080` | Shop-floor equipment context (units, operator sessions, pre-use checklists, defect reports): OLTP REST API routed by Kong, publishes `warehouse.equipment-management.events` through its outbox; the read-only `equipment-management-mcp` pod (`8090 → 8090`) is off until the cluster has pod slots |
| `partner-onboarding` | `80 → 8080` | Retail-network partner tier: seller and vendor applications and their review. OLTP REST API routed by Kong, publishes `retailnetwork.partner-onboarding.events` through its outbox (pre-create the topic: `docs/kafka-topics-partner-onboarding.md`) |
| `<service>-mcp`                            | `8090 → 8090`          | MCP server (Streamable HTTP at `/` and `/mcp`) — every context whose `helm-values/<context>.yaml` sets `mcp.enabled` (all 16 above, plus network-fulfillment and network-inventory-planning) |
| `<service>-reports`                        | `80 → 8092`             | Analytics read-only REST API (only where `analytics.enabled`, see `locals.tf`'s `analytics_services`) |
| `<service>-frontend`                       | `80 → 8080`             | Module Federation remote, proxied by the web gateway at `/mfes/<context>/` |
| `warehouse-console`                        | `80 → 8080`             | Console shell SPA, proxied by the web gateway at `/` |
| `warehouse-ops-agent`                      | `80 → 8095`             | Console-bff / MCP-client aggregator, routed by Kong at `/api/warehouse-ops-agent` |
| `postgres-postgresql` (`warehouse-data` ns)| `5432 → 5432`           | Shared Postgres release, one logical database per service |
| `kafka` (`warehouse-systems` ns)           | `9092 → 9092`, `9095`   | Kafka's CLIENT listener (in-cluster only — see `kafka-controller-0-external` above for the host-reachable EXTERNAL listener) |
| `otel-collector` (`observability` ns)      | `4317` (gRPC), `4318` (HTTP) | OTLP ingest — every service's exporter points here |
| `prometheus-alertmanager` (`observability` ns) | `9093 → 9093`        | Alertmanager (one replica, null receiver: nothing is delivered). `kubectl -n observability port-forward svc/prometheus-alertmanager 9093:9093`, then `http://localhost:9093` or `/api/v2/alerts` |
| `istiod` (`istio-system` ns)               | `15010`/`15012`/`443`/`15014` | Istio control plane (sidecar injection webhook, xDS) |

The analytics **projector** (`cmd/<svc>-projector`, admin port `8091`) has NO
Service at all — it is a Kafka consumer with nothing to route HTTP traffic
to, on purpose.

`warehouse-planning` follows the same shape with its own binary names: the
projector is `/app/planning-projector` and the reports binary
`/app/planning-reports` (Service `warehouse-planning-reports`, Kong route
`/api/warehouse-planning/reports/*` → `/reports/*`), both in the SAME image as the
api, backed by the separate `warehouse_planning_analytics` database (role
`warehouse_planning_analytics`; password generated by
`module.application["warehouse-planning"]`, DSN direct to Postgres, never
through PgBouncer, read by the chart from the `warehouse-planning-analytics-db`
Secret). Its projector consumer group is the fixed
`warehouse-planning-analytics`; its report endpoints are
`GET /reports/{bottleneck-frequency,shortage-trend,plan-throughput}`.

`product-master` likewise: projector `/app/product-projector` (admin `8091`,
consumer group `product-master-analytics`, topic
`warehouse.product-master.analytics`) and reports `/app/product-reports`
(Service `product-master-reports`, Kong route `/api/product-master/reports/*` →
`/reports/*`, endpoints `GET /reports/{master-data-quality,freshness}`), backed
by the separate `product_master_analytics` database (role
`product_master_analytics`, DSN direct to Postgres).

Known issue (product-master reports through Kong): the
`product-master-reports` HTTPRoute (`/api/product-master/reports` →
`/reports`) is declared, but requests to it are answered by the
`/api/product-master` route instead, so
`http://localhost:8000/api/product-master/reports/*` returns `404` from the
OLTP API (which has no `/reports/*` path). The reports service itself works
in-cluster: `kubectl -n warehouse-systems port-forward svc/product-master-reports 8092:80`.

The rest of product-master's deployment: the OLTP API (`EVENT_PUBLISHER=kafka`,
legacy importer group `product-master-legacy-import`), the read-only MCP server
`product-master-mcp` (read by `warehouse-ops-agent` through
`PRODUCT_MASTER_MCP_ENDPOINT`, `helm-values/warehouse-ops-agent.yaml`) and the
console remote `product-master-frontend` (`productmaster_mfe`,
`/mfes/product-master/`, `helm-values/product-master.yaml`). Its `ProductClassified` events on
`warehouse.product-master.events` feed local copies in inventory-storage
(`productMasterConsumerGroup`, `helm-values/inventory-storage.yaml`) and in
order-management, wes-work-planning and fulfillment-execution
(`PRODUCT_CLASSIFICATION_MODE=kafka`, each one's `helm-values/` file); no service reads classification from inventory-storage over REST
any more.

`inbound-receiving` (ASN, dock appointment, receipt) follows the same shape:
projector `/app/inbound-projector` (admin `8091`, consumer group
`inbound-receiving-analytics`, topic `warehouse.inbound-receiving.analytics`)
and reports `/app/inbound-reports` (Service `inbound-receiving-reports`, Kong
route `/api/inbound-receiving/reports/*` → `/reports/*`, endpoints
`GET /reports/{receiving-performance,freshness}`), backed by the separate
`inbound_receiving_analytics` database (role `inbound_receiving_analytics`, DSN
direct to Postgres). The same Kong reports-route caveat as product-master
above applies until that route issue is fixed. The OLTP API runs with
`EVENT_PUBLISHER=kafka`, `PRODUCT_MODE=kafka` (group `inbound-receiving-product`,
SKU copy from `warehouse.product-master.events`) and `DOCK_DOOR_MODE=kafka`
(group `inbound-receiving-dock-doors`, inbound-door copy from
`warehouse.facility.events`; `helm-values/inbound-receiving.yaml`). The
read-only MCP server `inbound-receiving-mcp` is read by `warehouse-ops-agent`
through `upstreams.inboundReceiving` (`helm-values/warehouse-ops-agent.yaml`),
and the console remote `inbound-receiving-frontend` is `inbound_mfe` at
`/mfes/inbound-receiving/` (`helm-values/inbound-receiving.yaml`). The handover: inventory-storage consumes
`ReceiptLineReceived` from `warehouse.inbound-receiving.events`
(`config.inboundReceiptConsumerGroup=inventory-storage-inbound-receipts`,
`helm-values/inventory-storage.yaml`, inventory-storage ADR 0037) and books
`StockReceived`, which leaves the service because inventory-storage runs
`EVENT_PUBLISHER=kafka`.

`slotting-optimization` (forward pick-slot plans by ABC velocity, human
approval; gap fix D10) is a `kind: service` entry in `terraform/apps.yaml` with
the full component set: the OLTP API, the analytics read side
(`analytics: true`; projector group `slotting-optimization-analytics`, topic
`warehouse.slotting-optimization.analytics`, slotting ADR 0006), the read-only MCP
server (`mcp.enabled`, Kong route `/api/mcp/slotting-optimization`; read by
`warehouse-ops-agent`) and the console remote `slotting-optimization-frontend`
(`slotting_mfe`, `/mfes/slotting-optimization/`, `frontend_remote` in the entry and
`frontend.enabled` in `helm-values/slotting-optimization.yaml`). Its role/database `slotting_optimization` and the
`slotting-optimization-db` Secret derive from that entry; the Kong route
`/api/slotting-optimization` is the chart's own `gatewayApi` HTTPRoute. The API
runs with `EVENT_PUBLISHER=kafka` (topic `warehouse.slotting-optimization.events`)
and four consumers, each with a stable group
(`helm-values/slotting-optimization.yaml`): `DEMAND_MODE=kafka`
(`slotting-optimization-demand`, from `warehouse.order-management.events`),
`PRODUCT_MODE=kafka` (`slotting-optimization-product`, from
`warehouse.product-master.events`), `LAYOUT_MODE=kafka`
(`slotting-optimization-layout`, from `warehouse.facility.events`) and
`RELOCATION_MODE=kafka` (`slotting-optimization-relocation`, inventory-storage's
`StockRelocated` from `warehouse.inventory.events`: per-plan execution progress,
slotting ADR 0010). Approved plans are executed as WES relocation work: the chain
is `SlotPlanApproved` → wes-work-planning (its inbound consumer, on whenever its
`kafka.enabled`, plans one `RELOCATE` work unit per move) → fulfillment-execution
`RELOCATE` task → `TaskCompleted` → inventory-storage's TaskCompleted consumer
(`config.taskCompletedConsumerMode=kafka`) relocates the stock and raises
`StockRelocated` → slotting-optimization. It needs the `RELOCATE` process path
(post-deploy seed step 1).

`pick-face-replenishment` (WMS: keeps forward pick faces stocked from reserve bins)
and `task-interleaving` (WES: recommends a nearby second task for an operator's
station trip) are `kind: service` entries in `terraform/apps.yaml` that carry
every optional component: the OLTP API, the read-only MCP server (`mcp.enabled`,
Kong route `/api/mcp/<name>`), the analytics read side and a console remote.
`analytics` is `{ secret_keys: [ANALYTICS_DATABASE_URL] }` because their charts
read only that key (no reader DSN): projector group
`pick-face-replenishment-analytics` / `task-interleaving-analytics` (topic
`warehouse.<name>.analytics`), reports Service `pick-face-replenishment-reports` /
`task-interleaving-analytics-reports` (the charts have no Kong reports route), DSN
from the `<name>-analytics-db` Secret, role/database `<db>_analytics`. The remotes
are `replenishment_mfe` (`/mfes/pick-face-replenishment/`) and
`task_interleaving_mfe` (`/mfes/task-interleaving/`). Each runs on real
Postgres and real Kafka only (their ADR 0006), so neither values file sets a `*_MODE`
variable. Role/database `pick_face_replenishment` / `task_interleaving` and the
`<name>-db` Secret derive from the entry (provisioning Job, ADR 0005); the Kong
route `/api/<name>` is the chart's own `gatewayApi` HTTPRoute. Consumer groups
(`helm-values/<name>.yaml`): pick-face-replenishment `-inventory`
(`warehouse.inventory.events`), `-slotting` (`warehouse.slotting-optimization.events`)
and `-layout` (`warehouse.facility.events`); task-interleaving `-fulfillment`
(`warehouse.fulfillment.events`) and `-layout`. They publish
`warehouse.pick-face-replenishment.events` / `warehouse.task-interleaving.events`
(plus a `.analytics` topic each), auto-created on first write. The chains: pick-face
replenishment → wes-work-planning (`REPLENISHMENT_MODE=kafka`, group
`wes-work-planning-replenishment`, its ADR 0042) plans `REPLENISH` work →
fulfillment-execution `REPLENISH` task → `TaskCompleted` → inventory-storage's
TaskCompleted consumer relocates the stock; task-interleaving ← fulfillment-execution's
`TaskAvailable`/`TaskClaimed`/`TaskCompleted`, and its `InterleavingHintIssued` →
fulfillment-execution (`TASK_INTERLEAVING_MODE=kafka`, group
`fulfillment-execution-interleaving`, its ADR 0051; advisory, fail-open). They need the
`REPLENISH` process path (post-deploy seed step 1) and the `replenish` capability on
the operators that should claim those tasks.

`returns-processing` (WMS: return authorization, receipt, inspection,
disposition) and `exception-management` (WES: the exception case ledger fed
by every sibling context's failure signals, triage/assignment/escalation/
resolution and the SLA sweeper) are `kind: service` entries in
`terraform/apps.yaml` with `repo_owner: IQVO`, `database: true`, the
one-key `analytics: { secret_keys: [ANALYTICS_DATABASE_URL] }` (their
charts' projector/reports read only that key) and the console remotes
`returns_mfe` (`/mfes/returns-processing/`) and `exceptions_mfe`
(`/mfes/exception-management/`). Each runs the OLTP api, the read-only MCP
server (`mcp.enabled`; no Kong route — the chart renders none, the
`<name>-mcp:8090` Service stays ClusterIP and warehouse-ops-agent reaches it
in-cluster), the analytics read side (projector group
`<name>-analytics`, topic `warehouse.<name>.analytics`, reports Service
`<name>-reports:80`, also with no Kong route) and the frontend remote
(`frontend.enabled`, `helm-values/<name>.yaml`). Role/database
`returns_processing` / `exception_management` and the `<name>-db` /
`<name>-analytics-db` Secrets derive from the entry (provisioning Job, ADR
0005). NOTE: unlike every older `kind: service`, these two charts ship no
`gatewayApi` values block and no httproute/ingress/kong-plugins templates,
so there is NO Kong route `/api/returns-processing` or
`/api/exception-management` yet — the OLTP and reports APIs are
ClusterIP-only until their charts grow the route templates (recorded as a
follow-up; Kong configuration belongs to the application charts, fleet
decision 2026-10-13). Consumer groups (`helm-values/<name>.yaml`):
returns-processing `-product-classification` (`warehouse.product-master.events`),
`-order-lines` (`warehouse.order-management.events`) and `-manifest`
(`warehouse.fulfillment.events`); exception-management `-fulfillment`
(`warehouse.fulfillment.events`), `-work-planning`
(`warehouse.work-planning.events`), `-network-fulfillment`
(`warehouse.network-fulfillment.events`), `-order-correlation`
(`warehouse.order-management.events`, auto-resolve correlation),
`-inventory` (`warehouse.inventory.events`) and `-returns`
(`warehouse.returns-processing.events`). They publish
`warehouse.returns-processing.events` / `warehouse.exception-management.events`
(plus a `.analytics` topic each), auto-created on first write. The handover:
`ReturnLineStaged` (the RESTOCK disposition) → inventory-storage's return-line
consumer (`config.returnLineConsumerGroup=inventory-storage-return-lines`,
`helm-values/inventory-storage.yaml`, inventory-storage ADR 0044) books
`StockReceived`; warehouse-ops-agent's two new MCP upstreams are pre-wired
in `helm-values/warehouse-ops-agent.yaml` (`RETURNS_PROCESSING_MCP_ENDPOINT`,
`EXCEPTION_MANAGEMENT_MCP_ENDPOINT` via extraEnv, inert until that repo
grows the clients). Neither values file sets a `*_MODE` variable (their
charts refuse one at render time).

**A structural gotcha worth knowing before you `kubectl port-forward pod/…`:**
every chart's `selectorLabels` helper emits only
`app.kubernetes.io/name`+`app.kubernetes.io/instance`, identical across the
OLTP, MCP, projector, and reports pods of the same service — so the OLTP
`Service` actually selects ALL of them, and which pod answers a given
request is undefined. Port-forward `pod/<exact-name>`, never `deploy/` or
`svc/`, when you need a specific one. product-master's chart is the exception:
each of its Services also selects `app.kubernetes.io/component`, so exactly
one Deployment answers (its `charts/product-master/tests/test_service_selectors.py`).

### ArgoCD

Installed by `terraform/10-platform/argocd.tf` (`helm-values/argocd.yaml`) in its own
`argocd` namespace. **Deliberately not on any host port** — neither product
edge (`:80` Nginx, `:8000` Kong) is meant to carry deployment-control-plane
traffic, and nothing publishes it (it is not in `scripts/k3s-edges.sh`).

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
```

Then open `https://localhost:8080` (self-signed cert; click through the
browser warning). Auth is **disabled**
(`configs.params."server.disable.auth"` in `helm-values/argocd.yaml`) to
match this fleet's fully-unauthenticated posture, so no login is needed.

`argocd-server`'s in-cluster Service (`argocd` namespace) listens on `80`
(HTTP, redirects) and `443` (HTTPS, the one used above); `argocd-repo-server`
on `8081`; `argocd-redis` on
`6379`. None of these need a host port — only `argocd-server` is ever
reached directly, and only via port-forward.

**Probe budgets and render parallelism** (`helm-values/argocd.yaml`). The
chart's 1 s timeout on `/healthz?full=true` fails chronically on a small node: on 2026-10-14 `argocd-server` had 98 liveness failures in 16 h and
`argocd-repo-server` was killed 23 times in 5 h (exit 137). When a Terraform
apply made all 16 Applications re-render at once (`helm template` ~14 s, git
fetch ~32 s, `GenerateManifest` up to ~78 s) the repo-server entered a
liveness-kill loop and every Application went `Unknown`, although the process
was healthy and only slow to answer. Two settings address it
([#83](https://github.com/IQVO/warehouse-infra/pull/83)):

| Setting | Value | Effect |
| --- | --- | --- |
| `server` and `repoServer` `livenessProbe` | `timeoutSeconds: 10`, `periodSeconds: 15`, `failureThreshold: 6` | A slow answer is no longer a kill. |
| `server` and `repoServer` `readinessProbe` | `timeoutSeconds: 5`, `failureThreshold: 6` | Same budget for readiness. |
| `configs.params."reposerver.parallelism.limit"` | `4` | Bounds concurrent `helm template` renders (chart default `0` = unlimited); excess requests queue instead of all slowing down together. |

These are Helm values for the ArgoCD release, so they take effect only after a
Terraform apply of `argocd.tf`; merging the PR changes nothing in a running
cluster.

**Probe budgets for the WCS controllers** (`helm-values/asrs-control.yaml`,
`helm-values/amr-fleet-control.yaml`). The same failure as ArgoCD's, on two
services: in the 8 days to 2026-12-03 `asrs-control` was liveness-killed 268
times and `amr-fleet-control` 208 times (exit 1). Both mains cancel their root
context only on SIGTERM, which on this cluster only the kubelet sends, so each
exit follows a probe kill. The two controllers used 5 to 26m CPU and had no
throttled period in the hours measured; they were only slow to answer
`/healthz` while the node's CPU was starved by build load on the same host.
`asrs-control` also has no `startupProbe` hook in its chart, so a boot slower
than about 25 s was killed before it could listen. Values only:

| Setting | Value | Effect |
| --- | --- | --- |
| `livenessProbe` | `timeoutSeconds: 5`, `failureThreshold: 6`; `asrs-control` also `initialDelaySeconds: 60` | A container must miss six probes in a row (about a minute) before it is killed; `asrs-control` gets a 60 s boot budget in place of a startup probe. |
| `readinessProbe` | `timeoutSeconds: 5`, `failureThreshold: 6` | A slow answer no longer drops the pod from its Service after 30 s. |

These are application values, so ArgoCD rolls the two Deployments when this
lands on `develop`. `material-flow-control` hard-codes its probes in its chart
and keeps the defaults (1 s, 3 failures); it carries a `startupProbe` and
restarted 16 times in the same 8 days. The harness template's own defaults
(1 s timeout, 3 failures) are what every other API container still runs with.

### CPU-request overlay

A k3s node holds 110 pods and a few CPUs. The charts request 50-100m CPU per container
(about 10 cores for ~76 app containers) while measured use is ~10 % of that, and every
Deployment is 1 replica with the default RollingUpdate (`maxSurge` 1). A fleet-wide
rollout therefore left new pods `Pending` (`Insufficient cpu`) and stalled (2026-10-14).
The overlay lowers `requests.cpu` to `25m` for every component whose chart default is
higher (API, MCP, analytics projector and reports, frontend, console); limits and memory
keep the chart defaults, so a busy pod can still burst.

* `helm-values/kind-resources/<app>.yaml` — one generated overlay per
  Application (the directory name is a legacy of the retired kind environment; ArgoCD
  reads it by path, so it stays), the LAST of its three value files
  (ADR 0002 D2): Helm deep-merges it, so only `requests.cpu` changes. Regenerate
  it when a chart adds a component with a CPU request above `25m`. A change
  deploys on merge to `develop`, through an ArgoCD sync.

After a sync, check that the containers request `25m` and that the node's
requested CPU dropped:

```bash
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.containers[*].resources.requests.cpu}{"\n"}{end}'
kubectl describe nodes | grep -A8 'Allocated resources'
```

The overlay is an environment setting for this small cluster; a production-like
environment uses the chart defaults.

---

## Process-path catalogue

process-path-management owns the process-path catalogue. The paths every
environment must define are declared in its repository
(`catalogue/paths.json`: `PICK`, `PACK`, `REBIN`, `SLAM`, `RELOCATE`, `DISPATCH`,
`REPLENISH`, each with its `intake`) and applied by its `scripts/seed_catalogue.py` — step 1 of the
[post-deploy seeds](#post-deploy-seeds). fulfillment-execution,
wes-work-planning, workforce-management and order-management read the catalogue
from `warehouse.process-path-management.events` (`PATH_CATALOGUE_SOURCE=kafka`
in their `helm-values/` files), not from a file.

`config/process-paths/sortable-fc.yaml` is the **frozen rollback target** of the
retired file-based catalogue: four paths, no `RELOCATE`, no `intake` (the file
schema the services' `filecatalog` loaders read is id / matchPrefix / direct /
requiredCapabilities only, so an `intake` there would be ignored). Do not edit it
to change paths; see its header and
`scripts/README-process-path-seed.md` (whose `seed-process-paths.py` was the
one-time YAML → process-path-management migration and is superseded by
`seed_catalogue.py`).

---

## Network inventory planning (NIP) runbook

`network-inventory-planning` is deployed like every application: its platform
contract (image build/load, database secrets, ArgoCD Application) by
`terraform/modules/application`, its configuration (Kong routes for the API and
`/reports`, MCP, console remote, analytics) by
`helm-values/network-inventory-planning.yaml`; `terraform/10-platform/network-inventory-planning.tf`
keeps its database names. One thing a plain
`terraform apply` does NOT do on an already-populated cluster:

1. **The dispatch path.** NIP releases the dispatch leg with
   `TRANSFER_DISPATCH_PATH_ID=dispatch-transfer`. process-path-management is the
   catalogue's source of truth (the YAML under `config/process-paths/` is frozen) and
   declares the `DISPATCH` family in `catalogue/paths.json` (its ADR 0035: matchPrefix
   `dispatch`, direct, capability `dispatch`, intake `STOCK_TRANSFER`). The path id is
   the fulfillment-execution task type, so the configured value must be `dispatch` or
   `dispatch-*`. Run `seed_catalogue.py` (step 1 of "Post-deploy seeds") once the
   declaration is on process-path-management's `develop`; until the path exists the
   dispatch leg is fail-closed (the saga stops after the pick). Floor stations need the
   `dispatch` capability to claim the task.

---

## Post-deploy seeds

Three idempotent seeds converge data the services own but no deploy step creates.
Run them after every deploy that changes their inputs (and once on a fresh
cluster), **in this order**, all through Kong; each has a `--dry-run` and each is a
no-op when nothing changed:

| # | Seed                                                                 | Owner / source of truth                                        | Why this position |
|---|----------------------------------------------------------------------|----------------------------------------------------------------|-------------------|
| 1 | process-path catalogue: `../process-path-management/scripts/seed_catalogue.py` | process-path-management `catalogue/paths.json` (its ADR 0033/0034) | adds `RELOCATE` (intake `SLOT_RELOCATION`, its ADR 0033), `DISPATCH` (`STOCK_TRANSFER`, ADR 0035) and `REPLENISH` (`REPLENISHMENT`, ADR 0036) and sets every path's `intake` (`PICK` = `CUSTOMER_ORDER`; `PACK`/`REBIN`/`SLAM` = `[]`). Every consumer (wes-work-planning, fulfillment-execution, workforce-management, order-management) gets it live from `warehouse.process-path-management.events`. It must run before anything routes work: before slotting-optimization approves a plan (wes-work-planning plans each move on `RELOCATE`) and before stock-transfer work is released |
| 2 | site transfer capability: `scripts/seed-transfer-capability.py`      | facility-layout `GET /site-roles/transfer-defaults` (its ADR-0035/0037) | turns on inter-site transfers between the sites whose role allows them; network-inventory-planning starts proposing transfers (and releasing their legs onto process paths) as soon as capabilities land, so the catalogue must already be converged |
| 3 | transfer lanes: `scripts/seed-transfer-lanes.py`                      | NIP's own lane catalogue (its ADR-0015), computed from the capabilities of step 2 and the sites' geography | NIP proposes a transfer only along an enabled lane whose origin may send and whose destination may receive, so the lanes follow the capabilities |

```bash
# 1. process-path catalogue (sibling checkout, the same layout the Makefile's CHARTS assume)
python3 ../process-path-management/scripts/seed_catalogue.py \
  --base-url http://localhost:8000/api/process-path-management --dry-run
python3 ../process-path-management/scripts/seed_catalogue.py \
  --base-url http://localhost:8000/api/process-path-management

# 2. site transfer capability
python3 scripts/seed-transfer-capability.py --dry-run
python3 scripts/seed-transfer-capability.py

# 3. transfer lanes (needs step 2: lanes follow the capabilities)
python3 scripts/seed-transfer-lanes.py --dry-run
python3 scripts/seed-transfer-lanes.py
```

The ten retail-network services have their own, separate, owner-run seed that is not one of
the three above: `make seed-network-dry-run`, then `make seed-network` (vendor `V-WS`, node
`SIM1`, topology, waves, catalogue, stock; idempotent). See `scripts/README-retail-network-seed.md`.

`seed_catalogue.py` exits 1 if any declared path is not converged (a DEACTIVATED id
or a changed immutable field such as `direct`: declare a new `pathId` in
`paths.json` instead); fix that before step 2. The first run after
process-path-management's `0009_intake` migration writes at most a `POST` for
each declared path that is absent (`RELOCATE`, `DISPATCH`, `REPLENISH`) and one `PUT` per path whose stored `intake` differs
from the declaration (`PICK`, and `RELOCATE` if it was created before intake
existed); every later run writes nothing. Check the result through Kong:

```bash
curl -s http://localhost:8000/api/process-path-management/process-paths/RELOCATE
curl -s http://localhost:8000/api/process-path-management/process-paths/PICK   # intake ["CUSTOMER_ORDER"]
```

`DISPATCH` (NIP's dispatch leg, see the NIP runbook above) is declared in
`paths.json` too, so the same seed creates it; the catalogue seed never touches
paths it does not declare.

### Site transfer capability (`scripts/seed-transfer-capability.py`)

Inter-site transfers (network-inventory-planning) only run between sites whose
transfer capability allows them, and facility-layout keeps that capability an
explicit, revisioned per-site command (its ADR-0035): nothing sets it
automatically and a site-role change never flips it (ADR-0037). The fleet decision
is that capability follows the site's role in the network; facility-layout
publishes that table as `GET /site-roles/transfer-defaults` and this seed applies it
once:

| Role (facility-layout `siteRole`)                                                                   | origin | destination |
|-----------------------------------------------------------------------------------------------------|--------|-------------|
| Robotics/Non-/Traditional/Soft-Lines Sortable FC, Sub-Same-Day FC, XL FC, Simulated FC              | yes    | yes         |
| Micro-FC                                                                                            | no     | yes         |
| Inbound Cross-Dock, National Inbound Cross-Dock, Returns Center                                     | yes    | no          |
| Fresh Grocery FC, Sortation Center, Delivery Station, Air Hub Gateway                               | no     | no          |

(The table above is for reading only: the script never hard-codes it, it reads the
endpoint, so facility-layout stays the single source of truth.)

```bash
# through Kong (default base URL http://localhost:8000/api/facility-layout,
# overridable with --base-url or $FACILITY_LAYOUT_BASE_URL)
python3 scripts/seed-transfer-capability.py --dry-run   # prints the plan, writes nothing
python3 scripts/seed-transfer-capability.py
```

For every **Active** site it reads `GET /sites/{siteCode}/transfer-capability` and
compares it with its role's default:

| Site state                                            | Action                                                              |
|-------------------------------------------------------|---------------------------------------------------------------------|
| already at the role's default                         | nothing (no PUT, so no revision and no `SiteCapabilityChanged`)     |
| differs from the role's default                       | `PUT /sites/{siteCode}/transfer-capability` (full snapshot) → revision + 1, `SiteCapabilityChanged` |
| `siteRole` `UNSPECIFIED`, or a role with no default row | **never touched**; listed under "sites needing an operator decision" |
| not Active (Decommissioned)                           | never touched (its capability is frozen)                            |

A never-set site reads as capable of nothing at revision 0; if its role's default is
also "neither" it is already at the target and is not written. The PUT carries no
version: a concurrent writer makes it lose with 409 `concurrent-modification`, after
which the script re-reads and re-PUTs (`--retries`, default 3) — or stops if the other
writer already set the target. A second run against an unchanged facility-layout
makes zero writes.

Exit codes: `0` every Active, classified site is at its default (or would be, with
`--dry-run`); `1` at least one site's read or PUT failed (the others are still
reconciled — re-run after fixing); `2` the defaults table or the site list could not
be read (nothing written). An `UNSPECIFIED` site is not a failure: classify it with
`PUT /sites/{siteCode}/role` and re-run. Unit tests: `make seed-scripts-test` (CI job
`seed-scripts`), against a stdlib fake of the facility-layout contract.

Verify a site afterwards:

```bash
curl -s http://localhost:8000/api/facility-layout/sites/ABE8/transfer-capability
```

### Transfer lanes (`scripts/seed-transfer-lanes.py`)

network-inventory-planning (NIP) proposes a transfer only along an **enabled lane** whose
origin may send and whose destination may receive (its ADR-0015). The lane catalogue is
NIP's own operator-managed data and no sibling publishes it, so a fresh cluster has none
and the scheduled rebalance pass can never propose anything. This seed computes the lanes
from the live capabilities (step 2) and from geography:

- for every origin, one directed lane to each of its **K nearest destinations** (default 4)
  in the **same country** within **2,500 km** (`--neighbours`, `--max-km`); no cross-border
  lanes;
- distance is great-circle between city centres (`scripts/data/site-coordinates.json`,
  geocoded from the `(City, ST)` in each site name with OpenStreetMap Nominatim, ODbL; a new
  site is added with `--refresh-coordinates`);
- `LeadTime` = (1 + ceil(km / 800)) days, `UnitHandlingCost` = 1 + ceil(km / 400). NIP scores a
  proposal as `quantity x UnitPriority - quantity x UnitHandlingCost - lead-time days`, so the
  cost is a relative weight, not a currency amount.

Idempotent: an identical lane is not written; a drifted one is updated (revision + 1); a lane
NIP has that the rule does not compute is **left alone** and listed (NIP has no DELETE;
disable one with `Enabled: false`). A capable site without coordinates (the simulator `SIM1`
has no city) gets no lane and is listed. Exit codes: `0` converged, `1` a PUT failed, `2`
sites/capabilities/lane catalogue/coordinates unreadable (nothing written). Unit tests:
`make seed-scripts-test`.

Rebalance **policies** (`PUT /v1/rebalance-policies`, per site + SKU: safety stock, target
stock, priority) are not seeded here: their numbers only mean something against real stock
and demand per site, so they follow the inventory seed.

---

## Prerequisites

Tools on the workstation (`up.sh` checks they are on `PATH`):

| Tool      | Version (verified on `darwin/arm64`) |
|-----------|--------------------------------------|
| Terraform | v1.5.7                               |
| Helm      | v4.2.4                               |
| kubectl   | v1.36.3, with the `k3s-multipass` context in `~/.kube/config` (client certificate or token auth; exec plugins are not supported) |
| python3   | any recent 3                         |
| gh        | to run `publish-images` and `k3s-pin-images.sh` |

No Docker daemon is needed: nothing is built or loaded locally.

Chart / image versions, all resolved against live registries rather than
guessed (see `terraform/10-platform/variables.tf` for the reasoning behind each pin):

| Component   | Chart                                                   | Version  | Image                                          |
|-------------|---------------------------------------------------------|----------|------------------------------------------------|
| PostgreSQL  | `oci://registry-1.docker.io/bitnamicharts/postgresql`   | `16.7.4` | `docker.io/bitnamilegacy/postgresql:17.5.0-debian-12-r3` |
| Istio       | `istio/base` + `istio/istiod`                           | `1.30.3` | upstream                                       |
| Kong        | `kong/kong`                                             | `3.4.1`  | Kong Gateway 3.9 + KIC 3.5                     |

### About that PostgreSQL pin

Bitnami moved its versioned public images behind "Bitnami Secure Images" in
2025. Two consequences, both handled in `terraform/10-platform/postgres.tf`:

* The **current** chart (18.x) defaults to `bitnami/postgresql:latest` — an
  unpinned rolling tag, which is not reproducible.
* The tag chart 16.7.4 ships by default, `bitnami/postgresql:17.5.0-debian-12-r3`,
  **no longer exists** in the free catalogue. Verified:

  ```
  $ docker manifest inspect bitnami/postgresql:17.5.0-debian-12-r3        -> not found
  $ docker manifest inspect bitnamilegacy/postgresql:17.5.0-debian-12-r3  -> amd64 + arm64
  ```

Chart `16.7.4` (appVersion 17.5.0) is the last coherent pair where the chart's
own default tag still exists verbatim under the frozen `bitnamilegacy` org, so
the stack stays both **pinned** and **pullable**. The chart's image-provenance
check is opted out of with `global.security.allowInsecureImages: true`, which
is exactly what that flag is for.

---

## Bring it up

The machines are not ours (ADR 0011): Terraform only talks to the k3s Kubernetes API, and every
image is pulled from `ghcr.io/iqvo/warehouse-infra/` at the tag pinned in
`terraform/targets/k3s.images.yaml`.

```bash
# 1. publish the images once per snapshot of the fleet (GitHub Actions, arm64), then pin them
gh workflow run publish-images.yml -R IQVO/warehouse-infra          # inputs: ref, ui_kit_ref, apps, platform
gh run watch -R IQVO/warehouse-infra
scripts/k3s-pin-images.sh --latest                                  # writes terraform/targets/k3s.images.yaml; commit it through a PR

# 2. plan, then bring it up (scripts/tf.sh and up.sh default to --target k3s)
scripts/tf.sh cluster plan                                          # no resources: reads the kubeconfig context
scripts/tf.sh platform plan
scripts/up.sh

# 3. reach the edges from this machine (127.0.0.1 only; asks for sudo once for port 80)
scripts/k3s-edges.sh                                                # UI :80, API :8000, Grafana :3000, ...
```

`scripts/up.sh` applies the three Terraform layers in order (ADR 0007): `00-cluster`
(creates nothing: it publishes the kubeconfig context's credentials), `10-platform`
(PostgreSQL and PgBouncer, Kafka, Istio, Kong, ArgoCD, observability, the Nginx web gateway,
the Gateway API `GatewayClass` and `Gateway`), then `20-apps`, one state per application
(ADR 0003): its Secrets, its role and database (a Job, see "Databases") and its ArgoCD
Application, whose `valuesObject` carries the pinned image tags. Apply the layers in this
order the first time: each reads the one before it through `terraform_remote_state` on the
local backend, and a changed platform output needs the platform applied before `20-apps`.

`terraform/targets/k3s.tfvars.json` names the kubeconfig context, the image registry and lock
file, and the cluster DNS IP. Its state is `terraform.tfstate.k3s` (applications:
`terraform.tfstate.d.k3s/<app>/`), its plugins `.terraform.k3s`. The packages are public, so no pull
Secret exists (if that changes: `TF_VAR_ghcr_token` creates one).

Equivalent by hand:

```bash
scripts/tf.sh cluster  apply -auto-approve
scripts/tf.sh platform apply -auto-approve
scripts/tf.sh apps     apply -auto-approve      # or: scripts/tf.sh app <name> apply
```

`scripts/tf.sh` (also `make cluster-plan`, `platform-plan`, `app-plan APP=<name>`,
`apps-plan` and the `-apply` twins) passes `terraform/terraform.tfvars` and the target file to every
layer, chooses an application's workspace with `TF_WORKSPACE` for that one
command, rejects a name that is not in `terraform/apps.yaml`, and waits up to
five minutes for a state lock. Changing one application touches only that application's state:

```bash
make app-plan  APP=product-master
make app-apply APP=product-master
```

Then verify end to end (with `scripts/k3s-edges.sh` running):

```bash
./scripts/smoke-test.sh
```

A k3s node holds 110 pods; the platform plus the fleet needs both nodes, so with the agent down
the applications that do not fit stay `Pending`. Check `kubectl get nodes` before and during an apply.

### If port 80 is taken

`scripts/k3s-edges.sh` forwards the UI on `:80`. If something on your machine already owns it, stop
that process first. The UI has to stay on `:80` (Kong's CORS origin is fixed to it); `EDGE_UI_PORT=8081`
moves it, but then the console no longer matches the CORS origin and you should call the API directly.

Tear down: `scripts/down.sh --target k3s --yes` (destroys the releases, not the machines).

## Route table

### APIs — Kong, on `http://localhost:8000`

Kong routes purely on path prefix (no Host header required), and strips the
whole `/api/<context>` prefix before proxying, so each pod sees the paths its
own chi router actually registers.

The prefix is not decoration: the old routes were a bare `/<service>`, which
collides head-on with the console shell's own client-side routes —
`/order-management` is a page in the SPA as well as an API namespace.

| Host URL                                                  | Kong route (strip-path)              | In-cluster service                                          |
|-----------------------------------------------------------|--------------------------------------|-------------------------------------------------------------|
| `http://localhost:8000/api/order-management/*`            | `/api/order-management` → `/*`       | `order-management.warehouse-systems.svc.cluster.local`      |
| `http://localhost:8000/api/inventory-storage/*`           | `/api/inventory-storage` → `/*`      | `inventory-storage.warehouse-systems.svc.cluster.local`     |
| `http://localhost:8000/api/wes-work-planning/*`           | `/api/wes-work-planning` → `/*`      | `wes-work-planning.warehouse-systems.svc.cluster.local`     |
| `http://localhost:8000/api/fulfillment-execution/*`       | `/api/fulfillment-execution` → `/*`  | `fulfillment-execution.warehouse-systems.svc.cluster.local` |
| `http://localhost:8000/api/workforce-management/*`        | `/api/workforce-management` → `/*`   | `workforce-management.warehouse-systems.svc.cluster.local`  |
| `http://localhost:8000/api/facility-layout/*`             | `/api/facility-layout` → `/*`        | `facility-layout.warehouse-systems.svc.cluster.local`       |
| `http://localhost:8000/api/labor-performance/*`           | `/api/labor-performance` → `/*`      | `labor-performance.warehouse-systems.svc.cluster.local`     |
| `http://localhost:8000/api/process-path-management/*`     | `/api/process-path-management` → `/*`| `process-path-management...svc.cluster.local`                |
| `http://localhost:8000/api/warehouse-planning/*`          | `/api/warehouse-planning` → `/*`     | `warehouse-planning.warehouse-systems.svc.cluster.local`    |
| `http://localhost:8000/api/product-master/*`              | `/api/product-master` → `/*`         | `product-master.warehouse-systems.svc.cluster.local` (`/api/product-master/reports/*` is meant for `product-master-reports` but currently lands here and 404s, see the known issue above) |
| `http://localhost:8000/api/inbound-receiving/*`           | `/api/inbound-receiving` → `/*`      | `inbound-receiving.warehouse-systems.svc.cluster.local` (`/api/inbound-receiving/reports/*` is meant for `inbound-receiving-reports`; same caveat as product-master) |
| `http://localhost:8000/api/slotting-optimization/*`       | `/api/slotting-optimization` → `/*`  | `slotting-optimization.warehouse-systems.svc.cluster.local` |
| `http://localhost:8000/api/pick-face-replenishment/*`     | `/api/pick-face-replenishment` → `/*` | `pick-face-replenishment.warehouse-systems.svc.cluster.local` |
| `http://localhost:8000/api/task-interleaving/*`           | `/api/task-interleaving` → `/*`      | `task-interleaving.warehouse-systems.svc.cluster.local`     |
| `http://localhost:8000/api/network-inventory-planning/*`  | `/api/network-inventory-planning` → `/*` | `network-inventory-planning.warehouse-systems.svc.cluster.local` |
| `http://localhost:8000/api/amr-fleet-control/*`           | `/api/amr-fleet-control` → `/*`      | `amr-fleet-control.warehouse-systems.svc.cluster.local`     |
| `http://localhost:8000/api/mcp/amr-fleet-control`         | `/api/mcp/amr-fleet-control` → `/mcp` | `amr-fleet-control-mcp.warehouse-systems.svc.cluster.local:8090` |
| `http://localhost:8000/api/a2a/amr-fleet-control/*`       | `/api/a2a/amr-fleet-control` → `/*`  | `amr-fleet-control-a2a.warehouse-systems.svc.cluster.local:8093` |
| `http://localhost:8000/api/material-flow-control/*`       | `/api/material-flow-control` → `/*`  | `material-flow-control.warehouse-systems.svc.cluster.local` |
| `http://localhost:8000/api/mcp/material-flow-control`     | `/api/mcp/material-flow-control` → `/mcp` | `material-flow-control-mcp.warehouse-systems.svc.cluster.local:8090` |
| `http://localhost:8000/api/a2a/material-flow-control/*`   | `/api/a2a/material-flow-control` → `/*` | `material-flow-control-a2a.warehouse-systems.svc.cluster.local:8093` |
| `http://localhost:8000/api/warehouse-ops-agent/*`         | `/api/warehouse-ops-agent` → `/*`    | `warehouse-ops-agent.warehouse-systems.svc.cluster.local`   |
| `http://localhost:8000/api/iqvo-assets-control/*`         | `/api/iqvo-assets-control` → `/*`    | `iqvo-assets-control.warehouse-systems.svc.cluster.local`   |
| `http://localhost:8000/api/equipment-management/*`        | `/api/equipment-management` → `/*`   | `equipment-management.warehouse-systems.svc.cluster.local`  |
| `http://localhost:8000/api/partner-onboarding/*`          | `/api/partner-onboarding` → `/*`     | `partner-onboarding.warehouse-systems.svc.cluster.local`    |
| `http://localhost:8010/api/mcp/iqvo-assets-control` (Agent Router) | `/api/mcp/iqvo-assets-control` → `/mcp` | `iqvo-assets-control-mcp.warehouse-systems.svc.cluster.local:8090` |
| `http://localhost:8010/api/a2a/iqvo-assets-control/*` (Agent Router) | `/api/a2a/iqvo-assets-control` → `/*` | `iqvo-assets-control-a2a.warehouse-systems.svc.cluster.local:8093` |

Container port 8080 is not an assumption: every `cmd/*/main.go` defaults
`HTTP_ADDR` to `":8080"` and every Dockerfile `EXPOSE`s 8080.

```bash
curl -i http://localhost:8000/api/inventory-storage/healthz
```

### UI — the Nginx web gateway, on `http://localhost`

| Host URL                              | In-cluster service                                            |
|---------------------------------------|---------------------------------------------------------------|
| `http://localhost/`                   | `warehouse-console.warehouse-systems.svc.cluster.local`       |
| `http://localhost/mfes/<context>/*`   | `<context>-frontend.warehouse-systems.svc.cluster.local`      |
| `http://localhost/assets-control/*`   | `iqvo-assets-control-frontend.warehouse-systems.svc.cluster.local` |

The gateway strips `/mfes/<context>` before proxying, so each remote's own nginx
sees root-relative paths. Each remote is built with Vite base
`/mfes/<context>/`, which keeps its chunks inside its own namespace. A standalone
UI (apps.yaml `web_path`, today only iqvo-assets-control at `/assets-control/`) is
proxied the same way: its prefix is stripped and its image is built with that
Vite base (publish-images passes `VITE_BASE=<web_path>`).

`scripts/tf.sh platform output routes`, `frontend_routes` and `product_endpoints` print the
live tables for the ports you actually applied.

---

## Databases

One PostgreSQL release, one logical database per application (and one more per
analytics read side), each with its own least-privilege owner role. They are
created by a Kubernetes Job per role (`terraform/modules/database`, run by
`terraform/modules/application`; [ADR 0005](docs/adr/0005-database-provisioning-by-jobs.md)):
the same apply creates them on an empty cluster or a populated one, sets the
role's password to the one Terraform generated, and holds the `Application`
back until they exist. No SQL is written by hand, and removing an application
never drops its data. The PgBouncer in front lists no database: it resolves any
name and checks credentials against Postgres. The table below is the original
set; `terraform/locals.tf` is the full list.

| Bounded context         | Database                | Owning role             |
|-------------------------|-------------------------|-------------------------|
| inventory-storage       | `inventory_storage`     | `inventory_storage`     |
| wes-work-planning       | `wes_work_planning`     | `wes_work_planning`     |
| workforce-management    | `workforce_management`  | `workforce_management`  |
| fulfillment-execution   | `fulfillment_execution` | `fulfillment_execution` |

Each role owns exactly one database; `REVOKE ALL ... FROM PUBLIC` strips the
implicit grant so no role can connect to another context's database. Since
PostgreSQL 15 the `public` schema is owned by `pg_database_owner`, so the
database owner already has full DDL rights on it.

Services reach it at
`postgres-postgresql.warehouse-data.svc.cluster.local:5432`.

Inspect it:

```bash
kubectl -n warehouse-data exec -it postgres-postgresql-0 -- \
  env PGPASSWORD=postgres psql -U postgres -c '\l'
```

**Storage now persists across pod restarts by default.**
`postgres_persistence_enabled` defaults to `true` (as of 2026-09-26 — data
durability was decided to matter more here than the old
reproducible-from-any-state disposability). Data now survives a pod
restart, and so does a stale database or role: removing an application leaves
its database behind (drop it by hand). A new application needs no SQL on a
populated volume, because its Job creates the role and database on the next
apply (ADR 0005). Set `-var postgres_persistence_enabled=false` to go back to the
old ephemeral emptyDir behavior, e.g. for a disposable CI/throwaway
cluster.

Credentials are deterministic dev values (`postgres` / `<db name>`), not
`random_password`, so the commands in this README are copy-pasteable and a
re-apply cannot rotate a credential out from under a running pod. **Local dev
only.**

---

## Secrets you must supply yourself: ANTHROPIC_API_KEY

warehouse-ops-agent's ADR-0004 model-backed Reasoner is wired real in this
cluster (`LLM_MODE=shadow` — it calls the real Anthropic API alongside the
deterministic policy, logs agreement, but never acts on the model's output
alone). Terraform creates the Kubernetes Secret
(`warehouse-ops-agent-anthropic`, from the ops agent's `secrets` entry in
`terraform/20-apps/main.tf`) but
**never generates or hardcodes the API key itself** — `var.anthropic_api_key`
defaults to `""`.

Supply the real value one of two ways, **never** by editing a tracked file:

```bash
export TF_VAR_anthropic_api_key="sk-ant-..."
make app-apply APP=warehouse-ops-agent
```

or copy `terraform/terraform.tfvars.example` to a gitignored
`terraform/terraform.tfvars` (already covered by `.gitignore`'s
`terraform/*.tfvars`) and fill in the real value there.

Leaving the key empty is fine for `terraform validate`/`plan` (the default
`""` is deliberately valid input, checked by CI). It is **not** fine for a
real `apply` with `LLM_MODE=shadow`: warehouse-ops-agent's own composition
root (`cmd/agent/reasoner.go`, ADR-0004) fails loudly at pod startup —
`LLM_MODE=shadow requires ANTHROPIC_API_KEY` — rather than silently running
without the model it was told to use. A `check` block in
`terraform/20-apps/main.tf` surfaces the same condition as a `terraform
plan`/`apply` warning so you don't have to wait for the crash loop to learn
it.

---

## Where the manifests live

**Decision: each service repo owns its own Helm chart; `warehouse-infra` owns
only the environment.** There is exactly one copy of every manifest.

> [ADR 0002](docs/adr/0002-application-delivery-boundary.md) extends this
> decision: application configuration lives in value files that ArgoCD reads
> from this repo (D2), and every application is registered through one
> `application` module ([ADR 0004](docs/adr/0004-one-application-registry.md),
> `terraform/20-apps/main.tf`). Both are done; the split below is what the code
> does.

All four services already ship a complete, well-formed Helm chart at
`<service>/charts/<service>/` — Deployment, Service, ServiceAccount, ConfigMap,
Secret, Ingress, HPA, with liveness/readiness probes already pointed at
`GET /healthz` and a `database.existingSecret` path already modelled. Copying
those into `warehouse-infra/k8s/<service>/` would have created a second home
for the same YAML and guaranteed drift.

So the split is:

* `<service>/charts/<service>/` — **shape of the workload.** Owned by the team
  that owns the service. Unchanged by this task.
* `warehouse-infra/helm-values/` — **the environment's configuration**, read by
  ArgoCD from this repo's `develop` as three value files per Application:
  `_platform.yaml` (Gateway parentRefs, Kafka brokers, Kong traces endpoint and
  CORS origin), `<service>.yaml` (everything else: routes, MCP, analytics,
  consumers, `existingSecret` names, sync-edge env) and
  `kind-resources/<service>.yaml` (the CPU overlay). See `helm-values/_README.md`.
* `warehouse-infra/terraform/` — **the platform contract**: the image build and
  its content-derived tag (the Application's only `valuesObject`), the
  `<service>-db` / `<service>-analytics-db` Secrets (pre-created, never a
  plaintext URL — see "Deploying a new bounded context" below) and the ArgoCD
  `Application` per service, not a direct `helm_release` — see that section
  for why.

`terraform/locals.tf` points each service at its chart via a relative
`chart_path` (`${path.module}/../../<service>/charts/<service>`), consumed by
the ArgoCD `Application` source's `path` field (`modules/application`).

### No application changes were required

**Zero Go source files, ports, or env-var names were changed, and none needed
to be.** Concretely:

* **Istio** needs no application change whatsoever. The
  `istio-injection=enabled` label on the `warehouse-systems` namespace is
  sufficient: istiod's mutating admission webhook rewrites the pod spec at
  admission time to add the `istio-proxy` sidecar and an init container that
  installs the iptables redirect. The app keeps listening on `:8080` and keeps
  serving `GET /healthz` exactly as it does under `docker-compose`. A pod going
  `2/2` is the sidecar, not a second app container.

  One thing that surprises people: on Istio 1.30 the sidecar is injected as a
  **native sidecar**, i.e. an entry in `.spec.initContainers` with
  `restartPolicy: Always` (the Kubernetes 1.29+ feature), *not* in
  `.spec.containers`. So this looks alarming but is correct:

  ```
  $ kubectl -n warehouse-systems get pod inventory-storage-... \
      -o jsonpath='{.spec.containers[*].name}'
  inventory-storage                       # <- only one!

  $ kubectl -n warehouse-systems get pod inventory-storage-... \
      -o jsonpath='{range .spec.initContainers[*]}{.name} {.restartPolicy}{"\n"}{end}'
  istio-init
  istio-proxy Always                      # <- the sidecar, counted in READY 2/2
  ```
* **Kong** needs no application change either. Routing is a stock Kubernetes
  `Ingress` with `ingressClassName: kong`, which the existing charts already
  template from `values.ingress`. The `konghq.com/strip-path: "true"`
  annotation removes the path prefix at the gateway, so the services keep
  serving the un-prefixed paths their routers already register.

Because the existing charts covered everything, **nothing was added to any
service repo** — there is no new `deploy/` folder anywhere and no service repo
was staged for commit.

---

## Deploying a new bounded context (GitOps via ArgoCD)

**ArgoCD is now the sole owner of every chart's Helm release lifecycle** —
every application in `terraform/20-apps/main.tf`'s registry (the
`kind: service` contexts, network-inventory-planning, network-fulfillment,
`warehouse-ops-agent`, `warehouse-console` and the EventCatalog: 17
Applications). Terraform still bootstraps the
platform (Postgres, Kafka, Istio, Kong, the Nginx web gateway, and
ArgoCD itself) and each application's platform contract, but it runs no
`helm install`/`upgrade` and writes no application configuration: each
Application renders its chart with the value files in `helm-values/`
(ADR 0002 D2).

**Registering a new application is two steps** (the
`add-or-change-a-service` skill has the detail): add an entry to
`terraform/apps.yaml` (its header documents the fields), and add
`helm-values/<app>.yaml` plus `helm-values/kind-resources/<app>.yaml`
(the plan fails while either is missing). Its role and database come with it
(ADR 0005). `terraform/20-apps/main.tf` turns the entry named after the selected
workspace into one instance of `terraform/modules/application`
([ADR 0004](docs/adr/0004-one-application-registry.md), the registry file:
[ADR 0007](docs/adr/0007-state-split-in-four-steps.md)). `make app-apply
APP=<name>` after adding an entry:

> **ADR 0007 status**: done. The registry (`terraform/apps.yaml`),
> `terraform/20-apps` (one workspace per application) and the layers
> `00-cluster` and `10-platform` are merged, and the live state was moved into
> them on 2026-10-18 by `scripts/migrate-state-to-layers.sh`
> ([ADR 0008](docs/adr/0008-one-migration-for-the-layers.md)). A checkout older
> than that layout must not apply: its root has no state any more.

1. Reads the service's image tag from the lock file (`terraform/targets/k3s.images.yaml`,
   written by `scripts/k3s-pin-images.sh` from a `publish-images` run). Nothing is built
   here; a service with no pinned tag fails the plan.
2. Creates its `<service>-db` Secret directly (the module's
   `kubernetes_secret.db`) — no chart ever sees a plaintext `DATABASE_URL`
   value through an ArgoCD `Application`'s Git/cluster-visible spec.
3. Applies a new `Application` CR pointed at that service's own
   `charts/<service>` in ITS OWN repo, with this repo's `helm-values/` files
   as its values (a second source, `ref: values`), `syncPolicy.automated.prune` and
   `.selfHeal` both on. ArgoCD picks it up, installs the release, and from
   then on continuously reconciles it — including reverting manual
   `kubectl` drift automatically, something the old one-shot `terraform
   apply` never did.

Check status with:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443 &
argocd app list                        # or: kubectl get applications -n argocd
argocd app get <service>
argocd app diff <service>              # should be empty on a healthy service
```

ArgoCD's own auth is **disabled** (`configs.params."server.disable.auth"` in
`helm-values/argocd.yaml`), matching this fleet's fully-unauthenticated
posture — every REST/MCP endpoint here already has no auth, and this was an
explicit, deliberate choice to keep ArgoCD consistent with that rather than
carve out an exception for the deployment control plane.

**ArgoCD is deliberately NOT exposed through either of the two product
edges** (`http://localhost` Nginx web gateway, `http://localhost:8000` Kong
API gateway) — both are reserved for product traffic per
[docs/exposure/localhost-edge-topology.md](docs/exposure/localhost-edge-topology.md).
Local admin access is `kubectl port-forward` only, same as above.

**Removing a service** is symmetric: delete its entry from `terraform/apps.yaml`,
`terraform apply`, and `prune: true` deletes both the `Application` and the
Helm release it owned — no orphaned resources left behind.

**Image tags are the pinned ones**, `<commit>[-<ui-kit commit>]-arm64`, written by
`publish-images` and pinned in `terraform/targets/k3s.images.yaml` (ADR 0011). Never a
floating tag such as `latest` or `local`: ArgoCD's sync only fires on an actual diff, and a
tag that never changes gives it nothing to detect.

---

## metrics-server (HPA support)

k3s ships metrics-server, so this repo installs none (`deploy_metrics_server` is gone,
ADR 0011). Every service chart in this fleet ships an `autoscaling/v2` HPA targeting
CPU/memory utilization, and the `metrics.k8s.io` API that k3s provides is what makes them
report real numbers instead of `<unknown>`. Verify it with:

```bash
kubectl top nodes
kubectl get hpa -n warehouse-systems
```

---

## Dashboards and alert rules (observability as code)

Both are GENERATED by `scripts/gen-context-dashboards.py` from one
per-context table (`CONTEXTS`); edit the table, re-run the script, commit
the output. Never hand-edit the JSON.

- `terraform/dashboards/contexts/<context>.json`: one Grafana dashboard per
  bounded context (plus `kong-gateway-overview.json`, `logs-overview.json`).
  5xx panels read Kong's `kong_http_requests_total` per route (API
  `<context>`, MCP `<context>-mcp`, reports `<context>-reports`), because
  otelchi records no status code. Contexts that export an outbox-lag gauge
  get a "Transactional outbox" row.
- `terraform/alerting/warehouse-alert-rules.json`: Prometheus alert rules,
  loaded by `observability.tf` into the prometheus chart's
  `serverFiles."alerting_rules.yml"`. Per context: `WarehouseKong5xxRatioHigh`
  (more than 5 % 5xx on one Kong route for 5 m), `WarehouseOutboxLagHigh`
  (outbox gauge above 60 s for 5 m; order-management, wes-work-planning,
  workforce-management, labor-performance, process-path-management) and
  `WarehousePodRestarting` (2 or more restarts in 15 m, from
  kube-state-metrics, which the same release now enables). Every rule's
  `runbook_url` annotation is that context's runbook page. There is no
  outbox dead-row rule (no context exports an attempt-cap metric; it is a log
  line and a SQL query) and no consumer-lag rule (no Kafka exporter runs).
- SLO burn-rate alerts, four per context in the sibling group
  `warehouse-<context>-slo` (same table, so rules, dashboards and runbook URLs
  cannot disagree). SLO 1 is API availability (99 % of Kong requests do not
  answer 5xx per day), SLO 2 is API latency (95 % of Kong requests have
  `kong_upstream_latency_ms` at or under 500 ms per day). Prometheus keeps 24 h
  (`retention`), so every window is one day, not 28 days. Burn = bad ratio /
  (1 − target); the day's budget lasts 24 h / burn:

  | Alert | SLO | Severity | Fires when (both windows hold, `for`) | Budget gone in |
  |---|---|---|---|---|
  | `WarehouseApiAvailabilityBurnFast` | 1 | critical | burn ≥ 14.4 over 1 h and 5 m (5xx ≥ 14.4 %), 2 m | ~100 min |
  | `WarehouseApiAvailabilityBurnSlow` | 1 | warning | burn ≥ 3 over 6 h and 30 m (5xx ≥ 3 %), 15 m | ~8 h |
  | `WarehouseApiLatencyBurnFast` | 2 | critical | burn ≥ 14.4 over 1 h and 5 m (slow ≥ 72 %), 2 m | ~100 min |
  | `WarehouseApiLatencyBurnSlow` | 2 | warning | burn ≥ 3 over 6 h and 30 m (slow ≥ 15 %), 15 m | ~8 h |

  Each is evaluated per Kong route and needs at least 30 requests in the long
  window, so one failed request on an idle local route cannot fire a critical
  alert. Kong 3.9 exports no `le="500"` bucket (its boundaries are 25, 50, 80,
  100, 250, 400, 700, 1000, … spelled `"400.0"`), so the latency rule counts on
  the nearest one, `le="400.0"`: a request between 400 and 500 ms counts as
  slow, which makes the alert slightly stricter than the 500 ms SLO. The
  existing `WarehouseKong5xxRatioHigh` stays as the coarse 5 %-for-5-minutes
  signal. The thresholds are constants at the top of the alert section of
  `scripts/gen-context-dashboards.py`.
- Alertmanager is ON in the Prometheus release (`observability.tf`): one
  replica, no PVC (emptyDir; silences on a disposable cluster are not worth a
  volume), 10m / 32Mi. Its only receiver is `null`, a receiver with no
  integrations, because a local cluster has no pager: **nothing is delivered
  anywhere**. What it gives is grouping (`group_by` alertname, context,
  service), inhibition (a `severity="critical"` alert inhibits the
  `severity="warning"` alerts with the same context and service), silences and
  the `/api/v2/alerts` view; a real receiver is added to
  `alertmanager.config.receivers` and the route when one exists. Prometheus
  finds it with no extra setting (the chart renders `alerting.alertmanagers`
  while `alertmanager.enabled` is true). Reach it with
  `kubectl -n observability port-forward svc/prometheus-alertmanager 9093:9093`;
  Grafana has an `Alertmanager` datasource for the same instance. Alerts also
  show on Prometheus `/alerts` and in the `ALERTS` series.

Gates: `make observability-check` (committed JSON equals the generator
output, valid JSON, no backslash escapes in PromQL, every `kind: service`
entry of `apps.yaml` has a dashboard, every rule names its runbook, every context
has the four SLO rules on a bucket Kong exports) and
`make alert-rules-check` (promtool `check rules` plus the unit tests in
`terraform/alerting/tests/`, including the burn-rate cases in
`warehouse-slo-burn-rules.test.yml` and the agent-operations cases in
`warehouse-agent-operations-rules.test.yml`; uses docker when `promtool` is not
installed).

Agent operations alerts (group `warehouse-agent-operations`): the two
model-backed paths answer 200 even when the model is down, because a
deterministic responder takes over, so the fallback share is the only signal
of a dead model path. `StorefrontAssistantFallbackHigh` fires when more than
half of the shopping-assistant turns over 15 minutes were answered
deterministically (at least 3 turns); `OpsAgentReasonerFallbackHigh` fires
when more than half of the ops agent's LLM arbitrations over 30 minutes fell
back (at least 3). Both link the fleet AI incident runbook.
Both run in the CI job `observability-as-code`.

---

## MCP 2026-07-28 conformance probe

`scripts/mcp-conformance-2026-07-28.py` (stdlib-only python3) checks, with raw
stateless HTTP and no `initialize`, that an MCP server speaks the 2026-07-28
revision (Agentic Standard v2). One table row per server, exit 1 on any FAIL:

| check | PASS when | FAIL hint |
|-------|-----------|-----------|
| `discover` | `server/discover` returns `result.supportedVersions` containing `2026-07-28` | `-32022 protocol version not supported`: the server runs go-sdk default options; set `mcp.StreamableHTTPOptions{Stateless: true}` in its `internal/adapters/inbound/mcp/server.go` |
| `tools` | `tools/list` works with no session id | the server demands an `Mcp-Session-Id` (or answers `-32022`) |
| `authority` | every tool declares `_meta["com.warehouse/authority"]` in `L1`..`L4` | WARN with the declared/total count; FAIL with `--require-authority` |
| `legacy` | `initialize` with protocolVersion `2025-06-18` still answers 200 | clients not yet migrated would break |

```bash
# explicit targets (repeatable)
python3 scripts/mcp-conformance-2026-07-28.py --target workforce-management=http://127.0.0.1:8090/mcp

# every MCP service of `scripts/exposure_inventory.py --kind mcps` (needs PyYAML),
# through Kong's prefix form: <base>/<service>
python3 scripts/mcp-conformance-2026-07-28.py --base http://localhost:8000/api/mcp --require-authority

# machine output / per-request timeout (seconds)
python3 scripts/mcp-conformance-2026-07-28.py --json --timeout 5 --base http://localhost:8000/api/mcp
```

It never prints session ids, headers or URL credentials. It is **opt-in** in
`scripts/run-mcp-acceptance.sh`: `MCP_CONFORMANCE=1` (plus
`MCP_CONFORMANCE_REQUIRE_AUTHORITY=1` for the strict authority check) runs it
against each server's port-forward after the Go SDK probe and fails the run once
every server was probed. The default stays off so today's acceptance does not
turn red before the fleet wave, and the `cluster-acceptance` workflow does not
set it. Unit tests (stdlib fakes of a conforming, a default-options and a
session-demanding server): `make mcp-conformance-test`, CI job
`mcp-conformance-probe`.

---

## Known gaps in the services (observed, deliberately not fixed here)

This task is infra-only. These are real and worth a follow-up in the service
repos, but rewriting handlers here would have been out of scope:

1. **`wes-work-planning` never runs its migrations.** `cmd/wes/main.go` calls
   `postgres.Connect()`, which is a bare `pgxpool.New()` — the other three
   services call `RunMigrations`/`Migrate` before serving. The pod starts,
   reports healthy and serves `GET /healthz` (the handler doesn't touch the
   database), but any endpoint that reads or writes will fail until
   `wes-work-planning/migrations` is applied by hand. Migrate-on-boot belongs
   in the service repo. This is observable on a running cluster — three of the
   four databases self-migrate, one does not:

   ```
   $ psql -U wes_work_planning    -d wes_work_planning    -c '\dt'
   Did not find any relations.
   $ psql -U inventory_storage    -d inventory_storage    -c '\dt'   ->  6 tables
   $ psql -U workforce_management -d workforce_management -c '\dt'   ->  7 tables
   $ psql -U fulfillment_execution -d fulfillment_execution -c '\dt' ->  6 tables
   ```

   Workaround until the service repo grows a migrate step:

   ```bash
   kubectl -n warehouse-systems exec deploy/wes-work-planning -c wes-work-planning -- ls migrations
   # then apply them with your migration tool of choice against wes_work_planning
   ```
2. **`fulfillment-execution` starts its inbound Kafka consumer
   unconditionally**, independent of `EVENT_PUBLISHER`. There is no broker in
   this cluster, so that goroutine logs connection failures on a loop. It is
   cosmetic — the HTTP server is unaffected and `/healthz` stays 200 — but it
   is noise in `kubectl logs`.
3. **No service's `/healthz` checks its database.** That makes the readiness
   probe a liveness probe in disguise: a pod can be `Ready` while its database
   is unreachable. Fine for a local cluster, wrong for anything real.
4. **Slow first boot on the three migrating services.** The chart's default
   liveness probe (`initialDelaySeconds: 5`, 3 failures) can kill a pod
   mid-migration on a cold database. Worked around in `helm-values/` by
   relaxing to `initialDelaySeconds: 15` / `failureThreshold: 6` — a values
   change only. A `startupProbe` in the charts would be the better fix.

---

## Tear down

```bash
cd warehouse-infra
./scripts/down.sh --target k3s --yes
```

That runs `terraform destroy` on `20-apps` (every application) and then on `10-platform`, and drops
the k3s state files. `00-cluster` is never destroyed (it creates nothing) and the machines are never
touched. Needs `--yes`: it deletes the Helm releases, the namespaces and the data.

---

## Layout

```
warehouse-infra/
├── README.md
├── docs/
│   └── adr/                     # architecture decision records; index in docs/adr/README.md
├── helm-values/                 # every application's Helm values, read by ArgoCD from develop (ADR 0002 D2; excerpt)
│   ├── _README.md
│   ├── _platform.yaml           # platform facts every chart reads (Gateway, Kafka, Kong traces/CORS)
│   ├── inventory-storage.yaml
│   ├── inbound-receiving.yaml
│   ├── slotting-optimization.yaml
│   ├── pick-face-replenishment.yaml
│   ├── task-interleaving.yaml
│   ├── returns-processing.yaml
│   ├── exception-management.yaml
│   ├── product-master.yaml
│   ├── wes-work-planning.yaml
│   ├── workforce-management.yaml
│   ├── argocd.yaml              # ArgoCD release values (probe budgets, render parallelism limit)
│   ├── kind-resources/          # generated per-Application CPU-request overlays (legacy directory name)
│   └── fulfillment-execution.yaml
├── scripts/
│   ├── up.sh                    # single entrypoint: the three layers in order + next steps
│   ├── tf.sh                    # terraform in one layer or one application's workspace
│   ├── migrate-state-to-layers.sh  # the recorded state mv of ADR 0007 step 2/3
│   ├── down.sh                  # destroy apps + platform on k3s, drop the layers' k3s state
│   ├── k3s-edges.sh             # port-forward the ClusterIP edges to 127.0.0.1
│   ├── k3s-pin-images.sh        # pin a publish-images run in terraform/targets/k3s.images.yaml
│   ├── smoke-test.sh            # curls all four /healthz through Kong
│   └── seed-transfer-capability.py  # post-deploy: site transfer capability from role defaults
└── terraform/
    ├── apps.yaml                # the application registry (ADR 0007), read by every layer
    ├── terraform.tfvars         # gitignored; one file, read by every layer
    ├── 00-cluster/              # describes the k3s cluster (reads the kubeconfig context); publishes its connection (own state)
    ├── 10-platform/             # Postgres, PgBouncer, Kafka, Istio, Kong, ArgoCD, observability, Gateway API (own state)
    │   ├── locals.tf            # local.platform (_platform.yaml), the registry (apps.yaml) and what derives from it
    │   ├── postgres.tf, pgbouncer.tf, kafka.tf, istio.tf, kong.tf, argocd.tf, ...
    │   └── outputs.tf           # incl. `platform`, the contract 20-apps reads (ADR 0007)
    ├── 20-apps/                 # one configuration, one workspace and state per application (ADR 0003)
    │   ├── main.tf              # the selected workspace's modules/application instance (ADR 0003)
    │   └── terraform.tfstate.d/<name>/   # gitignored
    ├── modules/
    │   ├── application/         # one application's platform contract: Secrets, pinned image tags, Application (ADR 0004)
    │   └── database/            # one role and database, created by a Job (ADR 0005)
    ├── templates/               # pgbouncer.ini, userlist, pgbouncer-auth.sql, web-gateway.conf
    ├── targets/                 # k3s.tfvars.json (the environment) and k3s.images.yaml (the pinned image tags)
    └── dashboards/, alerting/   # generated Grafana dashboards and Prometheus rules
```

---

## Design notes

**Why the cluster layer creates nothing.** The k3s cluster belongs to someone else (ADR 0011), and
kind is banned. `00-cluster` reads the credentials of one kubeconfig context (certificate or
token auth) and publishes them as a sensitive `connection` output; `10-platform` and `20-apps`
configure `kubernetes`, `helm` and `kubectl` from it through `terraform_remote_state`. A provider
therefore never depends on a resource of its own configuration, which is what the Kubernetes
provider's documentation asks for, and a missing cluster state is a plan error that names the layer
to apply first. A `check` block fails the plan, naming the variable, when the context cannot be
turned into credentials.

**Why `kong/kong` and not `kong/ingress`.** `kong/kong` is one release running
the gateway and the ingress controller as two containers in one pod, DB-less,
with KIC on by default. `kong/ingress` is an umbrella that splits them into two
subchart releases wired together by `gatewayDiscovery` — more moving parts and
more to go wrong, for no benefit at this scale. Routing started as plain
`Ingress` objects; it now uses Gateway API `HTTPRoute`s that each chart
renders against the shared `warehouse-gateway` Gateway
(`terraform/10-platform/gateway-api.tf`, `deploy_gateway_api`, on by default). The Gateway API
`GatewayClass` and the `Gateway` are declarative `kubectl_manifest`
resources, so Terraform detects and repairs drift
([ADR 0006](docs/adr/0006-declarative-gateway-api.md)); the CRDs themselves are k3s's own
(ADR 0011).

**Istio sidecars are off, istiod and Kiali are on** (ADR 0016: `deploy_istio = true`, `deploy_kiali = true`;
set either to `false` to drop them and free two pod slots). Kiali has no mesh traffic to draw until
sidecars come back. The applications namespace is
`istio-injection=disabled`: a stock k3s node's inotify limit (128 instances, a host setting we may
not change) is exhausted by the sidecars around 50 pods, and they also take ~100 containers from a
node capped at 110 pods (ADR 0011). Sidecar mode rather than ambient stays the intended shape if
sidecars come back: it needs no CNI DaemonSet and no ztunnel.

**Why images come from GitHub and Terraform only pins them.** One manual workflow
(`.github/workflows/publish-images.yml`) builds every image of `apps.yaml` on native arm64 runners from one
ref of every repository and pushes `ghcr.io/iqvo/warehouse-infra/<name>:<commit>[-<ui-kit commit>]-arm64`.
`scripts/k3s-pin-images.sh <run-id>` writes the tags to `terraform/targets/k3s.images.yaml`, and
`modules/application` puts the registry, repository and tag into each Application's `valuesObject`.
An application with no pinned tag fails the plan, so a deploy can only ever run an image that exists on
GitHub. Nothing is built or side-loaded locally (ADR 0011).

## Documentation

The infrastructure is documented in warehouse-docs' fleet-operations and
architecture pages (<https://iqvo.github.io/warehouse-docs/>); the per-context
deployment registry is `terraform/apps.yaml` and the ADRs for every
infra-level decision live in docs/adr/ in this repo.

## Local development / quality gate

`make check` runs every infra gate (terraform fmt/validate via scripts/tf.sh,
helm-lint over the fleet charts, chart-selector-check, alert-rules-check,
guide-lint); `make check-fast` is the pre-push subset.

## Tests

CI jobs: `acceptance-units` (unit sensors), `terraform` (plan-time checks),
`observability-as-code` (dashboards and alert rules), `shellcheck`,
`seed-scripts`, `mcp-conformance-probe`, `helm-lint`, `chart-selector-check`, `guide-lint`.

## Architecture Decision Records

The ADR index is docs/adr/ — 9 decisions (record-architecture-decisions,
application delivery boundary, per-application terraform state, and the rest).

## License

MIT — see [LICENSE](LICENSE).
