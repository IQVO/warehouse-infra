#!/usr/bin/env python3
"""The Agent console's browser path to the agents (ADR 0017, iqvo-assets-control ADR 0014).

The page at the web origin sends A2A to the Agent Router's localhost edge, so three facts must agree:
the UI's a2aBaseUrl names that edge (scripts/k3s-edges.sh EDGE_A2A_PORT, default 8010) under the fleet's
/api/a2a path, the Agent Router grants CORS to the web origin, and it grants no credentials.
"""
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
AGENT_ROUTER_TF = (ROOT / "terraform" / "10-platform" / "agent-router.tf").read_text()
EDGES = (ROOT / "scripts" / "k3s-edges.sh").read_text()
APP = yaml.safe_load((ROOT / "helm-values" / "iqvo-assets-control.yaml").read_text())


class AgentConsoleEdgeTest(unittest.TestCase):
    def test_the_ui_reaches_agents_at_the_agent_router_edge(self):
        port = re.search(r'edge_selector "\$\{EDGE_A2A_PORT:-(\d+)\}"', EDGES)
        if port is None:
            self.fail("k3s-edges.sh no longer forwards the Agent Router on EDGE_A2A_PORT")
        self.assertEqual(APP["web"]["config"]["a2aBaseUrl"], f"http://localhost:{port[1]}/api/a2a")
        self.assertTrue(APP["a2a"]["enabled"])
        self.assertEqual(APP["a2a"]["route"]["path"], "/api/a2a/iqvo-assets-control")

    def test_the_agent_router_grants_cors_to_the_web_origin_only(self):
        block = AGENT_ROUTER_TF.split('resource "kubectl_manifest" "agent_router_cors"', 1)
        self.assertEqual(len(block), 2, "agent-router.tf has no agent_router_cors SecurityPolicy")
        body = block[1].split("\nresource ", 1)[0]
        self.assertIn('kind       = "SecurityPolicy"', body)
        self.assertIn('name  = "agent-router"', body)
        self.assertIn("allowOrigins     = [local.web_origin]", body)
        self.assertIn("allowCredentials = false", body)
        self.assertNotIn('"*"', body)


if __name__ == "__main__":
    unittest.main()
