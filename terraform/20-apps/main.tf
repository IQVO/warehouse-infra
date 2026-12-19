# One application, chosen by the Terraform CLI workspace (ADR 0003 decisions
# 1-3, ADR 0007 step 2). `terraform/applications.tf` is this file's sibling
# in the still-shared root state; the two stay in lockstep by construction
# because both derive from the same `apps.yaml` entry and the same
# `modules/application` -- read that file's header for what each field of an
# entry means and why registering an application only touches apps.yaml plus
# its value files.
#
# TF_WORKSPACE picks the entry, never `terraform workspace select` (ADR 0003
# decision 2): see Makefile's app-plan/app-apply/apps-plan/apps-apply.

locals {
  registry = yamldecode(file("${path.module}/../apps.yaml")).applications
  # Guarded below by the precondition: `default` and any name missing from
  # the registry fail the plan with a message naming the real problem,
  # instead of a bare "key not found" against local.registry.
  app_name = terraform.workspace

  oltp_endpoints = {
    pooled_host = local.platform.pgbouncer_host
    pooled_port = local.platform.pgbouncer_port
    direct_host = local.platform.postgres.host
    direct_port = local.platform.postgres.port
  }

  # Secrets whose values come from Terraform variables, not from Git. Kept
  # here rather than read off the platform state because it is static
  # per-application configuration, not a platform fact -- same reasoning as
  # applications.tf's own copy, which this one must stay identical to until
  # ADR 0007 step 4 gives it one home.
  application_secrets = {
    "warehouse-ops-agent" = {
      anthropic = { ANTHROPIC_API_KEY = var.anthropic_api_key }
    }

    # storefront-bff's conversational shopping assistant (its ADR 0010): the same
    # Anthropic key, shipped as the storefront-bff-anthropic Secret the chart's
    # assistant.llm.existingSecret names (helm-values/storefront-bff.yaml).
    "storefront-bff" = {
      anthropic = { ANTHROPIC_API_KEY = var.anthropic_api_key }
    }

    # shipping-and-tracking's always-on encryption material: the ship-to
    # snapshot key (base64 of exactly 32 bytes, hence random_id) and the
    # stop-key HMAC secret. Generated, never from Git or a variable, so no
    # key can ever reach this public repo or a tfvars file; the module ships
    # them as the shipping-and-tracking-crypto Secret the chart's
    # crypto.existingSecret names (helm-values/shipping-and-tracking.yaml).
    "shipping-and-tracking" = {
      crypto = {
        SHIP_TO_ENCRYPTION_KEY = random_id.shipping_and_tracking_ship_to_key.b64_std
        STOP_KEY_SECRET        = random_password.shipping_and_tracking_stop_key_secret.result
      }
    }
  }

  # lookup(), not a bare index: on the "default" workspace (nobody has set
  # TF_WORKSPACE yet) there is no registry entry at all, and every local
  # below must still evaluate to something try() can fall through on so the
  # `check` block below -- not a crash during local evaluation -- is what
  # reports the real problem.
  a = lookup(local.registry, local.app_name, {})

  deploy = try(local.a.deploy_with, "services") == "frontends" ? var.deploy_frontends : var.deploy_services

  chart = {
    repo_url = "https://github.com/${try(local.a.repo_owner, "claudioed")}/${local.app_name}.git"
    path     = "charts/${local.app_name}"
  }

  # Whether the application has an image of its own (apps.yaml build_image, or
  # publish_image for an image rebuilt as a public copy): the tag comes from the
  # lock file, the image from ghcr.io. Nothing is built here (ADR 0011).
  image = try(local.a.build_image, true) || try(local.a.publish_image, false) ? {} : null

  # A standalone web UI (apps.yaml web_path) is decided from the registry
  # here, like a site: its tag goes to web.image.tag.
  frontend = try(local.a.site, false) ? (
    var.deploy_frontends ? { values_key = "image" } : null
    ) : try(local.a.web_path, null) != null ? (
    var.deploy_frontends ? { values_key = "web" } : null
    ) : (
    contains(local.platform.frontend_apps, local.app_name) ? {} : null
  )

  database = try(local.a.database, false) ? merge(local.oltp_endpoints, {
    name = replace(local.app_name, "-", "_")
    user = replace(local.app_name, "-", "_")
  }) : null

  analytics_database = try(local.a.analytics, false) != false ? {
    name        = "${replace(local.app_name, "-", "_")}_analytics"
    user        = "${replace(local.app_name, "-", "_")}_analytics"
    host        = local.platform.postgres.host
    port        = local.platform.postgres.port
    secret_keys = try(local.a.analytics.secret_keys, ["ANALYTICS_DATABASE_URL", "ANALYTICS_READER_DATABASE_URL"])
  } : null

  secrets = lookup(local.application_secrets, local.app_name, {})

  # warehouse-ops-agent's image, chosen per machine through terraform.tfvars
  # (ops-agent.tf's header) -- the only application-owned Terraform value
  # (applications.tf's `application_helm_values`); every other application's
  # configuration lives in its value files. Kept identical to ops-agent.tf's
  # `ops_agent_terraform_values` until ADR 0007 step 4 gives it one home.
  ops_agent_image_tag = "latest"

  ops_agent_terraform_values = {
    image = {
      repository = var.ops_agent_image_repository
      tag        = var.ops_agent_image_tag != "" ? var.ops_agent_image_tag : local.ops_agent_image_tag
      pullPolicy = var.ops_agent_image_repository == "ghcr.io/iqvo/warehouse-ops-agent" ? "Always" : "IfNotPresent"
    }
  }

  # Edge exposure by authority (ADR 0019). An application with `mcp_edge_policy: true` in apps.yaml has its public
  # MCP route rendered as an MCPRoute whose toolSelector.include is its list in the pinned copy of warehouse-docs'
  # agent-edge-policy.json (terraform/agent-edge-policy.json, scripts/check-agent-edge-policy.py keeps it honest).
  # Terraform owns this, not the application's value file: the allowlist is generated from the catalogue, so a tool that
  # becomes L3 leaves the edge at the next policy refresh without an edit to helm-values/. An application with nothing
  # to expose gets no public MCP route at all, never an MCPRoute with an empty list.
  edge_policy  = jsondecode(file("${path.module}/../agent-edge-policy.json")).routes
  edge_on      = try(local.a.mcp_edge_policy, false)
  edge_include = try(local.edge_policy[local.app_name].include, [])
  edge_values = local.edge_on ? {
    mcp = { route = {
      enabled      = length(local.edge_include) > 0
      type         = "MCPRoute"
      toolSelector = { include = local.edge_include }
    } }
  } : {}

  helm_values = merge(local.app_name == "warehouse-ops-agent" ? local.ops_agent_terraform_values : {}, local.edge_values)

  # The tags come from the lock file (ADR 0011), never from the checkouts.
  # Absent app = not published yet: the precondition on the module's registry
  # input says which script publishes it.
  image_lock = yamldecode(file("${path.module}/../${var.image_lock_file}")).images
  locked     = lookup(local.image_lock, local.app_name, {})

  module_registry = {
    prefix       = var.image_registry
    image_tag    = try(local.locked.image, null)
    frontend_tag = try(local.locked.frontend, null)
    pull_secret  = try(local.platform.image_pull_secret, "")
  }

  values_source = {
    repo_url        = "https://github.com/IQVO/warehouse-infra.git"
    target_revision = "develop"
    dir             = "helm-values"
    local_dir       = "${path.module}/../../helm-values"
  }
}

# shipping-and-tracking's encryption material (see application_secrets above):
# random_id renders base64 of exactly 32 bytes (the key length the cipher
# requires); the stop-key HMAC secret is URL-safe like every fleet password.
resource "random_id" "shipping_and_tracking_ship_to_key" {
  byte_length = 32
}

resource "random_password" "shipping_and_tracking_stop_key_secret" {
  length  = 32
  special = false
}

# An MCPRoute is enforced only by the external processor of a Gateway that carries a GatewayConfig (10-platform,
# agent-router.tf). On a platform without it the route would still serve, and serve every tool: the filter would be
# decoration. So the plan fails here instead (ADR 0019). A terraform_data, not a `check`: a check only warns.
resource "terraform_data" "agent_edge_guard" {
  lifecycle {
    precondition {
      condition     = !local.edge_on || try(local.platform.agent_edge_processor, "disabled") != "disabled"
      error_message = "${local.app_name} has mcp_edge_policy: true, but the platform has no Agent Router external processor (10-platform deploy_agent_edge_processor = false): its MCPRoute would expose every tool. Apply 10-platform with deploy_agent_edge_processor = true first (ADR 0019)."
    }
    precondition {
      condition     = !local.edge_on || contains(keys(local.edge_policy), local.app_name)
      error_message = "${local.app_name} has mcp_edge_policy: true but terraform/agent-edge-policy.json has no route for it: refresh the pinned copy (scripts/check-agent-edge-policy.py)."
    }
  }
}

module "application" {
  source     = "../modules/application"
  depends_on = [terraform_data.agent_edge_guard]

  name   = local.app_name
  deploy = local.deploy

  apps_namespace   = local.platform.apps_namespace
  argocd_namespace = local.platform.argocd_namespace
  registry         = local.module_registry

  postgres       = local.platform.postgres
  platform_ready = local.platform.gateway_ready

  chart              = local.chart
  image              = local.image
  frontend           = local.frontend
  database           = local.database
  analytics_database = local.analytics_database
  secrets            = local.secrets
  values             = local.values_source
  helm_values        = local.helm_values
}
