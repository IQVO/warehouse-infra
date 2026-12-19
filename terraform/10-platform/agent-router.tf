# ---------------------------------------------------------------------------
# Agent Router (Envoy AI Gateway) — unified access to generative AI services.
#
# Three Helm releases, exactly the upstream install order
# (https://theagentrouter.ai/docs/getting-started/installation, pinned to
# the v1.3.0 GitHub release per ADR 0011 — every deploy uses a version that
# exists as a release/tag on GitHub):
#
#   1. Envoy Gateway (oci://docker.io/envoyproxy/gateway-helm, v1.10.0) —
#      the data plane Agent Router builds on. Its values come from the
#      upstream manifests/envoy-gateway-values.yaml: the Backend API and the
#      xdsTranslator extension-manager hooks pointed at the
#      ai-gateway-controller extension server are REQUIRED, without them the
#      controller cannot fine-tune the xDS resources.
#   2. ai-gateway-crds-helm — every CRD (AIGatewayRoute, AIServiceBackend,
#      BackendSecurityPolicy, MCPRoute, QuotaPolicy, ...). Split into its own
#      chart upstream so CRD lifecycle is independent of the controller's.
#   3. ai-gateway-helm — the controller + extproc filter.
#
# Coexistence with Kong: Envoy Gateway reconciles only GatewayClasses whose
# controllerName is io.envoyproxy.gatewayclass/gatewayclass-controller; the
# Kong GatewayClass (gateway-api.tf) keeps its own controller. The two data
# planes never touch each other's Gateways or HTTPRoutes. Nothing is exposed
# north-south by this file: creating a Gateway of the eg class, the
# AIGatewayRoutes and the provider credentials are application configuration,
# done later per use case (same split as kong.tf vs the services' HTTPRoutes).
#
# The cluster's vendored Gateway API bundle (gateway-api.tf, v1.6.2) already
# satisfies the v1.6.1 the v1.3.0 release notes require.
# ---------------------------------------------------------------------------

resource "kubernetes_namespace" "envoy_gateway_system" {
  metadata {
    name = var.envoy_gateway_namespace
    labels = {
      "warehouse.local/tier" = "platform"
    }
  }
}

resource "kubernetes_namespace" "agent_router" {
  metadata {
    name = var.agent_router_namespace
    labels = {
      "warehouse.local/tier" = "platform"
    }
  }
}

resource "helm_release" "envoy_gateway" {
  depends_on = [kubernetes_namespace.envoy_gateway_system]

  name       = "eg"
  repository = "oci://docker.io/envoyproxy"
  chart      = "gateway-helm"
  version    = var.envoy_gateway_chart_version
  namespace  = var.envoy_gateway_namespace

  timeout = 600
  wait    = true

  # Values mirrored from upstream manifests/envoy-gateway-values.yaml @
  # v1.3.0. The extension-server FQDN must match the namespace and Service
  # name the ai-gateway-helm release creates below.
  values = [yamlencode({
    config = {
      envoyGateway = {
        gateway = {
          controllerName = "gateway.envoyproxy.io/gatewayclass-controller"
        }
        logging = {
          level = {
            default = "info"
          }
        }
        provider = {
          type = "Kubernetes"
        }
        extensionApis = {
          # Not strictly required, but recommended by upstream for
          # backward/future compatibility.
          enableEnvoyPatchPolicy = true
          # Required: enable the Backend API for AI service backends.
          enableBackend = true
        }
        # Required: Agent Router needs to fine-tune the xDS resources
        # Envoy Gateway generates.
        extensionManager = {
          hooks = {
            xdsTranslator = {
              translation = {
                listener = { includeAll = true }
                route    = { includeAll = true }
                cluster  = { includeAll = true }
                secret   = { includeAll = true }
              }
              post = ["Translation", "Cluster", "Route"]
            }
          }
          service = {
            fqdn = {
              hostname = "ai-gateway-controller.${var.agent_router_namespace}.svc.cluster.local"
              port     = 1063
            }
          }
        }
      }
    }
  })]
}

resource "helm_release" "agent_router_crds" {
  depends_on = [kubernetes_namespace.agent_router]

  name       = "aieg-crd"
  repository = "oci://docker.io/envoyproxy"
  chart      = "ai-gateway-crds-helm"
  version    = var.agent_router_chart_version
  namespace  = var.agent_router_namespace

  timeout = 600
  wait    = true
}

resource "helm_release" "agent_router" {
  depends_on = [helm_release.envoy_gateway, helm_release.agent_router_crds, kubernetes_secret.agent_router_mcp_session]

  name       = "aieg"
  repository = "oci://docker.io/envoyproxy"
  chart      = "ai-gateway-helm"
  version    = var.agent_router_chart_version
  namespace  = var.agent_router_namespace

  # ADR 0019 decision 4: the MCP session key is derived from a seed Terraform owns (below), not from the seed the chart
  # would generate on install. Changing the seed ends open MCP sessions, which the stateless 2026-07-28 handshake does not use.
  values = var.deploy_agent_edge_processor ? [yamlencode({
    controller = { mcp = { sessionEncryption = { existingSecret = local.agent_router_mcp_session_secret } } }
  })] : []

  timeout = 600
  wait    = true
}

# ---------------------------------------------------------------------------
# Edge exposure by authority (ADR 0019): the pieces an MCPRoute needs on the Agent Router.
#
#  - The seed: a Secret in the controller's namespace holding the key `seed` (the chart's `existingSecret` contract).
#    Never in git: random_password lives in state only.
#  - The GatewayConfig, in the GATEWAY's namespace (it must sit next to the Gateway that references it), deploys the
#    external processor alongside the Gateway's proxy. The processor does the tool filtering; without it an MCPRoute
#    is not enforced and its `toolSelector` is decoration. Requests are small: the cluster is pod- and CPU-capped.
#  - The Gateway below names the GatewayConfig by annotation (aigateway.envoyproxy.io/gateway-config).
#
# All of it is behind var.deploy_agent_edge_processor (default false). 20-apps refuses an application with
# `mcp_edge_policy: true` while the platform output `agent_edge_processor` is "disabled".
# ---------------------------------------------------------------------------

locals {
  agent_router_mcp_session_secret = "agent-router-mcp-session-seed"
  agent_router_gateway_config     = "agent-router-edge"
}

resource "random_password" "agent_router_mcp_session_seed" {
  count = var.deploy_agent_edge_processor ? 1 : 0

  length  = 48
  special = false
}

resource "kubernetes_secret" "agent_router_mcp_session" {
  count      = var.deploy_agent_edge_processor ? 1 : 0
  depends_on = [kubernetes_namespace.agent_router]

  metadata {
    name      = local.agent_router_mcp_session_secret
    namespace = var.agent_router_namespace
  }

  data = {
    seed = random_password.agent_router_mcp_session_seed[0].result
  }
}

resource "kubectl_manifest" "agent_router_gateway_config" {
  count      = var.deploy_agent_edge_processor ? 1 : 0
  depends_on = [helm_release.agent_router_crds, helm_release.agent_router]

  yaml_body = yamlencode({
    apiVersion = "aigateway.envoyproxy.io/v1alpha1"
    kind       = "GatewayConfig"
    metadata = {
      name      = local.agent_router_gateway_config
      namespace = var.envoy_gateway_namespace
    }
    spec = {
      extProc = {
        kubernetes = {
          resources = {
            requests = { cpu = "25m", memory = "64Mi" }
            limits   = { memory = "256Mi" }
          }
        }
      }
    }
  })
}

# ---------------------------------------------------------------------------
# The Agent Router shared Gateway (ADR 0014) — the data-plane entry point the
# fleet's A2A routes attach to.
#
# Envoy Gateway's chart does NOT create a GatewayClass: it only runs the
# controller, which reconciles GatewayClasses whose controllerName is
# gateway.envoyproxy.io/gatewayclass-controller (verified live after the
# helm_release.envoy_gateway apply: `kubectl get gatewayclass` listed only
# istio/istio-remote/kong). So both objects are declared here, following the
# same kubectl_manifest pattern as the Kong GatewayClass/Gateway in
# gateway-api.tf (declarative: a drift or deletion is a plan diff, not a
# silent absence).
#
# The listener allows routes from EVERY namespace: the application charts
# render their a2a HTTPRoutes in the apps namespace and attach them to this
# Gateway cross-namespace via the parentRefs of helm-values/_platform.yaml
# (the a2a anchor points here since ADR 0014). The Gateway API CRDs are
# already the cluster's own (k3s gateway-api-crd HelmChart, see
# gateway-api.tf's header comment) — nothing to install.
# ---------------------------------------------------------------------------

# The data plane's Service MUST be ClusterIP (ADR 0011's exposure rule:
# NodePort/LoadBalancer answer on the node's LAN address and the fleet is
# unauthenticated). Envoy Gateway's default is LoadBalancer, and on k3s that
# also spawns one klipper svclb pod PER NODE — observed live after the
# gateway landed (two svclb pods on a pod-capped cluster, and :80 published
# on the LAN). This EnvoyProxy config, attached to the GatewayClass via
# parametersRef, is EG's supported way to change the data-plane Service type.
resource "kubectl_manifest" "agent_router_envoyproxy" {
  depends_on = [helm_release.envoy_gateway]

  yaml_body = yamlencode({
    apiVersion = "gateway.envoyproxy.io/v1alpha1"
    kind       = "EnvoyProxy"
    metadata = {
      name      = "agent-router-proxy-config"
      namespace = var.envoy_gateway_namespace
    }
    spec = {
      provider = {
        type = "Kubernetes"
        kubernetes = {
          envoyService = {
            type = "ClusterIP"
          }
        }
      }
    }
  })
}

resource "kubectl_manifest" "agent_router_gateway_class" {
  depends_on = [helm_release.envoy_gateway]

  yaml_body = yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "GatewayClass"
    metadata = {
      name = "eg"
    }
    spec = {
      controllerName = "gateway.envoyproxy.io/gatewayclass-controller"
      parametersRef = {
        group     = "gateway.envoyproxy.io"
        kind      = "EnvoyProxy"
        name      = kubectl_manifest.agent_router_envoyproxy.name
        namespace = var.envoy_gateway_namespace
      }
    }
  })
}

resource "kubectl_manifest" "agent_router_gateway" {
  depends_on = [kubectl_manifest.agent_router_gateway_class, kubectl_manifest.agent_router_gateway_config]

  # Every MCP and A2A route attaches to the parentRefs in
  # helm-values/_platform.yaml (ADR 0014 for A2A, ADR 0015 for MCP): they must
  # name this Gateway's name, namespace and listener. The REST routes are
  # Kong's and are checked on the Kong Gateway in gateway-api.tf.
  lifecycle {
    precondition {
      condition = alltrue([
        for ref in concat(
          local.platform.a2a.route.parentRefs,
          local.platform.mcp.route.parentRefs,
        ) : ref.name == "agent-router" && ref.namespace == var.envoy_gateway_namespace && ref.sectionName == "http"
      ])
      error_message = "helm-values/_platform.yaml a2a and mcp parentRefs must all point at Gateway agent-router in namespace ${var.envoy_gateway_namespace}, listener http."
    }
  }

  yaml_body = yamlencode({
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "Gateway"
    metadata = merge({
      name      = "agent-router"
      namespace = var.envoy_gateway_namespace
      }, var.deploy_agent_edge_processor ? {
      annotations = { "aigateway.envoyproxy.io/gateway-config" = local.agent_router_gateway_config }
    } : {})
    spec = {
      gatewayClassName = kubectl_manifest.agent_router_gateway_class.name
      listeners = [{
        name     = "http"
        protocol = "HTTP"
        port     = 80
        allowedRoutes = {
          namespaces = {
            from = "All"
          }
        }
      }]
    }
  })
}

# CORS on the Agent Router for the one page origin that calls agents from a browser: iqvo-assets-control's Agent
# console (ADR 0017, app ADR 0014) sends A2A JSON-RPC from http://localhost to http://localhost:8010/api/a2a/<context>.
# Attached to the Gateway, so it covers every A2A (and MCP) route; the origin is the web gateway's own
# (local.web_origin, frontends.tf), the same single origin Kong grants. No credentials: the fleet is unauthenticated.
# The headers are the A2A 1.0 client's (A2A-Version, A2A-Extensions and the legacy X-A2A-Extensions).
resource "kubectl_manifest" "agent_router_cors" {
  depends_on = [kubectl_manifest.agent_router_gateway]

  yaml_body = yamlencode({
    apiVersion = "gateway.envoyproxy.io/v1alpha1"
    kind       = "SecurityPolicy"
    metadata = {
      name      = "agent-router-cors"
      namespace = var.envoy_gateway_namespace
    }
    spec = {
      targetRefs = [{
        group = "gateway.networking.k8s.io"
        kind  = "Gateway"
        name  = "agent-router"
      }]
      cors = {
        allowOrigins     = [local.web_origin]
        allowMethods     = ["GET", "POST", "OPTIONS"]
        allowHeaders     = ["content-type", "a2a-version", "a2a-extensions", "x-a2a-extensions"]
        exposeHeaders    = ["a2a-version", "a2a-extensions"]
        allowCredentials = false
        maxAge           = "10m"
      }
    }
  })
}
