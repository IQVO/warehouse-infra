# ADR 0016: istiod and Kiali are deployed again

## Status

Accepted (2026-12-05, requested by the owner). Amends ADR 0011 decision 4(a)
(istiod and Kiali were left off together with the sidecars).

## Context

ADR 0011 turned the Istio sidecars off and, with them, istiod and Kiali: with no
proxies they configured and drew nothing, and each held a pod slot on a
110-pod node. The owner needs the Kiali service-mesh UI at `http://localhost:20001`
(`scripts/k3s-edges.sh` already forwards it and skips it while the Service is absent).

## Decision

1. `deploy_istio` and `deploy_kiali` default to `true` in `terraform/10-platform`.
   `kiali.tf` is gated on both and on `deploy_observability`.
2. Sidecar injection stays off (`istio_injection_enabled = false`); the inotify
   limit reasoning of ADR 0011 is unchanged. Kiali shows the control plane and
   configuration validation, not traffic, until sidecars return.
3. Kiali keeps `auth.strategy = anonymous` and is a ClusterIP Service reached only
   by the loopback port-forward (every endpoint of this fleet is unauthenticated).

## Consequences

- Two more pods (istiod, Kiali) plus istiod's HPA headroom; the cluster has 220 pod
  slots and 194 pods running at the time of writing.
- Setting either variable to `false` returns to the ADR 0011 shape.
