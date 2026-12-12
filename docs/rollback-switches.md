# Rollback switches (deliberately off) and how to flip them

The fleet keeps a few synchronous REST edges that are BUILT but switched OFF in
the reference deployment. Each one is the documented rollback path for a live
event-fed edge: flipping it restores a synchronous lookup without redeploying
code.

Every switch is a value in the consumer's `helm-values/<context>.yaml` (ADR 0002
D2, `docs/adr/0002-application-delivery-boundary.md`): a dedicated chart value
where the chart has one, otherwise an `extraEnv` entry. A flip is a values
change: edit the file, check it with `helm template` (see
`helm-values/_README.md`), merge to `develop`, and ArgoCD rolls the pods. No
`terraform apply` is involved, and a revert is a Git revert.

## R6 — inventory-storage -> facility-layout classification lookup

- Live edge it backs up: K4 (`config.locationLookupMode: kafka` in
  `helm-values/inventory-storage.yaml`, rendered to `LOCATION_LOOKUP_MODE`:
  facility events into a local cache).
- Off switch: `permissive` (the chart default) accepts every bin. The documented
  rollback is `config.locationLookupMode: http` plus `config.facilityLayoutBaseUrl:
  http://facility-layout.warehouse-systems.svc.cluster.local:80` (both dedicated
  chart values, so never `extraEnv`), calling
  `GET /locations/{code}/classification` on the stow hot path.
- When to flip: only if the facility-events feed is broken AND stow placement rules
  must keep enforcing (the cache going stale fails open today).

## R10 — workforce-management -> labor-performance performance lookup

- Live edge it backs up: K17 (`LABOR_PERFORMANCE_MODE=kafka-cache`,
  `TaskPerformanceRecorded` into a local cache).
- Off switch: `LABOR_PERFORMANCE_MODE=http` plus `LABOR_PERFORMANCE_BASE_URL`
  (both kept adjacent in `helm-values/workforce-management.yaml`'s `extraEnv` for
  exactly this flip), calling `GET /task-types/{taskType}/performance`.
- When to flip: only if the labor-performance events feed is broken AND
  ProposePathPlan must keep enriching with measured rates.

## R11 — fulfillment-execution -> material-flow-control container transports

- Edge it gates: fulfillment-execution requests the transport of a task's
  container from material-flow-control (`POST /transport-requests`) and applies
  MFC's facts from `warehouse.material-flow-control.events` (fulfillment-execution
  ADR 0067, plan 05b). A task whose container must be moved waits in the new
  `AwaitingContainer` status until the container arrives.
- Switch: `MATERIAL_FLOW_CONTROL_MODE` in `helm-values/fulfillment-execution.yaml`'s
  `extraEnv`, next to `MATERIAL_FLOW_CONTROL_BASE_URL`
  (`http://material-flow-control.warehouse-systems.svc.cluster.local`) and
  `MATERIAL_FLOW_CONTROL_PICK_STATION` (`ST1`, the goods-to-person station of
  material-flow-control's default layout). Merged as `off`: nothing is called, no
  consumer and no dispatcher start, tasks behave as before. `permissive` does not
  exist for this edge (the binary refuses it at boot).
- Flip to `http`: a values merge, goes live on merge via ArgoCD (no apply).
  User-gated; do it only after the fulfillment-execution release that carries the
  edge (Task 11 of plan 05b) is pinned and applied, and after the operator exit
  for a stalled `AwaitingContainer` task is decided (ADR 0067, D8). Smoke one
  REPLENISH or goods-to-person PICK afterwards.
- Roll back: set the value back to `off` (a Git revert of the flip). A task already
  in `AwaitingContainer` stays there until its container arrives; with the mode off
  no consumer applies the arrival, so check `GET /tasks` for the status before
  rolling back and finish or cancel those tasks first.

## Process-path catalogue: Kafka back to the frozen file

- Live: fulfillment-execution, wes-work-planning and workforce-management read the
  catalogue from process-path-management's events (`PATH_CATALOGUE_SOURCE=kafka`
  in each one's `extraEnv`, `pathCatalogue.enabled: false`).
- Rollback, in each of the three files: drop the `PATH_CATALOGUE_SOURCE` entry and
  set `pathCatalogue.enabled: true` with the content of
  `config/process-paths/sortable-fc.yaml` as `pathCatalogue.content`. That file is
  the pre-RELOCATE, pre-intake catalogue (see its header).
- When to flip: only if the process-path-management topic is unusable and the
  three consumers cannot become ready.

## Flipped ON on 2026-10-17 (for the record)

- K19: network-fulfillment `config.eventPublisher: kafka`
  (`helm-values/network-fulfillment.yaml`) — the context's own analytics projector
  and reports read the stream it publishes.
- R8: fulfillment-execution `LOCATION_ROLE_MODE=http`
  (`helm-values/fulfillment-execution.yaml`) — registration-time station-location
  role check; not a rollback switch, a first switch-on.
