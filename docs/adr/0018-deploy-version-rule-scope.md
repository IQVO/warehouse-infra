# ADR 0018: the "deploy a released version" rule covers the artifacts, not the Terraform source

## Status

Accepted (2026-12-06). Closes issue #322. Refines the standing rule "every deploy uses a version that
exists as a release or tag on GitHub" (ADR 0011).

Correction (2026-12-18): decision 3 says `.terraform.lock.hcl` pins the provider versions, but the lock files were
gitignored, so providers were bounded only by the `~>` constraints in each layer's `versions.tf`. Fixed the same day:
`terraform/10-platform/.terraform.lock.hcl` and `terraform/20-apps/.terraform.lock.hcl` are committed (versions as applied,
hashes for darwin_arm64, darwin_amd64, linux_amd64 and linux_arm64). `00-cluster` has no providers, so it has no lock file.
To bump a provider: `terraform init -upgrade` in the layer, then
`terraform providers lock -platform=darwin_arm64 -platform=darwin_amd64 -platform=linux_amd64 -platform=linux_arm64`.

## Context

The 2026-12-05 platform apply (ADR 0016: istiod and Kiali) ran from develop commit `c27a3fd`, which has
no tag. warehouse-infra has never had a tag or a GitHub release: its CI has no release job and all six
layered phases were applied from develop. Issue #322 asked whether a platform apply must come from a tag.

## Decision

1. The rule binds every ARTIFACT a deploy puts on the cluster: each container image tag, each Helm chart
   version and each provider version must exist as a release or tag upstream (or in GHCR for our own).
2. The Terraform source commit is not a release artifact. It is recorded, not gated: `scripts/tf.sh apply`
   prints a `provenance:` line with the commit, whether the work tree is dirty and the exact tag if HEAD
   has one. A tag-only apply would block every apply until infra grows a release process, and it would add
   nothing to the guarantee the rule exists for (no deploy of a version nobody published).
3. Enforcement per artifact kind, all before anything changes:
   - images: `scripts/check-pinned-images.py` (PR 321) fails `plan` and `apply` on a tag missing in its registry;
   - Helm charts: `terraform plan` fetches the pinned chart version and fails when it does not exist;
   - providers: `.terraform.lock.hcl` pins released versions.

## Check of the apply that raised the question

| Artifact | Deployed | Exists upstream |
|---|---|---|
| istio `base` and `istiod` charts | 1.30.3 | chart index lists 1.30.3; git tag `1.30.3` |
| istiod image | `registry.istio.io/release/pilot:1.30.3` | same release |
| `kiali-server` chart | 2.31.0 | chart index lists 2.31.0 |
| Kiali image | `quay.io/kiali/kiali:v2.31.0` | git tag `v2.31.0` |

The apply met the rule for every artifact it deployed.

## Consequences

- If the owner wants a tag-only apply, the work is: a release job in `ci.yml` (develop to main, as the services
  do), a first release, and a `tf.sh` refusal on `git describe --exact-match` failing. This ADR does not
  block that; it records why it was not done.
- The provenance line makes the commit of every apply visible in the run log.
