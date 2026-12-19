#!/usr/bin/env python3
"""scripts/check-agent-edge-policy.py (ADR 0019): the pinned edge policy and the registry flag."""
import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "check-agent-edge-policy.py"
spec = importlib.util.spec_from_file_location("check_agent_edge_policy", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

GOOD = {"version": 1, "generatedFrom": "agent-capability-graph.json", "mechanism": "MCPRoute toolSelector.include",
        "routes": {"yard-management": {"path": "/api/mcp/yard-management", "include": ["get_visit", "list_visits"]},
                   "pricing": {"path": "/api/mcp/pricing", "include": ["get_price"]}}}
REGISTRY = """applications:
  yard-management:
    kind: service
    mcp_edge_policy: true

  pricing:
    kind: service
"""


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.pin = self.dir / "pin.json"
        self.registry = self.dir / "apps.yaml"
        self.registry.write_text(REGISTRY)

    def write(self, policy, path=None):
        path = path or self.pin
        path.write_text(json.dumps(policy))
        return path

    def run_check(self, *args):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = check.main(["--pin", str(self.pin), "--registry", str(self.registry), *args])
        return code, out.getvalue()


class Shape(Case):
    def test_a_good_policy_passes(self):
        self.write(GOOD)
        code, out = self.run_check()
        self.assertEqual(code, 0, out)
        self.assertIn("2 route(s), 3 tool(s)", out)

    def test_a_wrong_public_path_fails(self):
        bad = json.loads(json.dumps(GOOD))
        bad["routes"]["pricing"]["path"] = "/api/mcp/other"
        self.write(bad)
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("pricing: path is '/api/mcp/other'", out)

    def test_duplicates_and_bad_names_fail(self):
        bad = json.loads(json.dumps(GOOD))
        bad["routes"]["pricing"]["include"] = ["get_price", "get_price"]
        bad["routes"]["yard-management"]["include"] = ["Get-Visit"]
        self.write(bad)
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("duplicates", out)
        self.assertIn("must be a list of tool names", out)

    def test_an_unknown_version_fails(self):
        self.write({**GOOD, "version": 2})
        self.assertEqual(self.run_check()[0], 1)

    def test_a_route_with_an_extra_key_fails(self):
        bad = json.loads(json.dumps(GOOD))
        bad["routes"]["pricing"]["exclude"] = ["x"]
        self.write(bad)
        self.assertEqual(self.run_check()[0], 1)


class RegistryFlag(Case):
    def test_flagged_application_without_a_route_fails(self):
        no_yard = json.loads(json.dumps(GOOD))
        del no_yard["routes"]["yard-management"]
        self.write(no_yard)
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("yard-management: mcp_edge_policy is true but the policy has no route", out)

    def test_flagged_application_with_an_empty_allowlist_fails(self):
        empty = json.loads(json.dumps(GOOD))
        empty["routes"]["yard-management"]["include"] = []
        self.write(empty)
        code, out = self.run_check()
        self.assertEqual(code, 1)
        self.assertIn("allowlist is empty", out)

    def test_only_the_flagged_entry_is_read(self):
        self.assertEqual(check.flagged_applications(self.registry), ["yard-management"])

    def test_the_real_registry_flags_nothing_until_the_pilot_is_switched_on(self):
        real = check.flagged_applications(check.REGISTRY)
        self.assertLessEqual(set(real), {"yard-management"})


class Drift(Case):
    def test_identical_producer_is_no_drift(self):
        self.write(GOOD)
        producer = self.write(GOOD, self.dir / "producer.json")
        code, out = self.run_check("--against", str(producer))
        self.assertEqual(code, 0, out)
        self.assertIn("no drift", out)

    def test_a_tool_that_became_l3_leaves_the_producer_and_is_reported(self):
        self.write(GOOD)
        moved = json.loads(json.dumps(GOOD))
        moved["routes"]["yard-management"]["include"] = ["get_visit"]
        moved["routes"]["yard-management"]["include"].append("recommend_next_door")
        producer = self.write(moved, self.dir / "producer.json")
        code, out = self.run_check("--against", str(producer))
        self.assertEqual(code, 1)
        self.assertIn("yard-management: producer adds ['recommend_next_door'], removes ['list_visits']", out)

    def test_a_new_producer_route_is_reported(self):
        self.write(GOOD)
        more = json.loads(json.dumps(GOOD))
        more["routes"]["checkout"] = {"path": "/api/mcp/checkout", "include": ["get_checkout"]}
        producer = self.write(more, self.dir / "producer.json")
        code, out = self.run_check("--against", str(producer))
        self.assertEqual(code, 1)
        self.assertIn("checkout: in the producer, not in the pin", out)


class Refresh(Case):
    def test_refresh_pins_a_valid_policy(self):
        self.write({"version": 1, "routes": {"pricing": GOOD["routes"]["pricing"]}})
        new = self.write(GOOD, self.dir / "new.json")
        code, _ = self.run_check("--refresh", str(new))
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(self.pin.read_text()), GOOD)

    def test_refresh_refuses_an_invalid_policy_and_keeps_the_pin(self):
        self.write(GOOD)
        bad = self.write({"version": 1, "routes": {"pricing": {"path": "/x", "include": []}}}, self.dir / "bad.json")
        code, out = self.run_check("--refresh", str(bad))
        self.assertEqual(code, 1)
        self.assertIn("refusing to pin", out)
        self.assertEqual(json.loads(self.pin.read_text()), GOOD)


class ThePin(unittest.TestCase):
    def test_the_committed_pin_is_valid(self):
        self.assertEqual(check.validate(check.load(check.PIN)), [])


if __name__ == "__main__":
    unittest.main()
