#!/usr/bin/env python3
"""Keep terraform/agent-edge-policy.json honest (ADR 0019).

The file is a PINNED COPY of warehouse-docs `docs/architecture/agent-edge-policy.json`, the allowlist the Agent Router
shows an external agent: per MCP server, the tools whose confirmation is `none`. It is generated there from the
capability graph; this repository only pins and checks it, like any producer contract.

  check-agent-edge-policy.py                  offline gate (CI): shape of the pin, and every application with
                                              `mcp_edge_policy: true` in terraform/apps.yaml has a non-empty route
  check-agent-edge-policy.py --against FILE   also fail when the pin differs from FILE (the producer's copy)
  check-agent-edge-policy.py --fetch          the same, reading warehouse-docs main with `gh api` (owner-run drift check)
  check-agent-edge-policy.py --refresh FILE   validate FILE, then overwrite the pin with it

Stdlib only. Exit 0 when clean, 1 on a finding, 2 on a usage or read error.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PIN = ROOT / "terraform" / "agent-edge-policy.json"
REGISTRY = ROOT / "terraform" / "apps.yaml"
PRODUCER = "repos/IQVO/warehouse-docs/contents/docs/architecture/agent-edge-policy.json?ref=main"
TOOL = re.compile(r"^[a-z][a-z0-9_]*$")
ENTRY = re.compile(r"^  ([a-z0-9][a-z0-9-]*):\s*(?:#.*)?$")
FLAG = re.compile(r"^    mcp_edge_policy:\s*true\s*(?:#.*)?$")


def load(path: Path) -> dict:
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise SystemExit(f"cannot read {path}: {error}") from None


def validate(policy: dict) -> list[str]:
    """Findings about the shape of a policy document."""
    if not isinstance(policy, dict):
        return ["the policy is not a JSON object"]
    findings = []
    if policy.get("version") != 1:
        findings.append(f"version is {policy.get('version')!r}, this check understands 1")
    routes = policy.get("routes")
    if not isinstance(routes, dict) or not routes:
        return findings + ["routes is missing or empty"]
    for name, route in sorted(routes.items()):
        if not isinstance(route, dict) or set(route) != {"path", "include"}:
            findings.append(f"{name}: a route has exactly path and include")
            continue
        if route["path"] != f"/api/mcp/{name}":
            findings.append(f"{name}: path is {route['path']!r}, the public path is /api/mcp/{name}")
        include = route["include"]
        if not isinstance(include, list) or not all(isinstance(t, str) and TOOL.match(t) for t in include):
            findings.append(f"{name}: include must be a list of tool names")
        elif len(set(include)) != len(include):
            findings.append(f"{name}: include has duplicates")
    return findings


def flagged_applications(registry: Path) -> list[str]:
    """Applications with `mcp_edge_policy: true`, read without PyYAML (the registry is a flat, indented file)."""
    names, current = [], None
    for line in registry.read_text().splitlines():
        if (match := ENTRY.match(line)):
            current = match.group(1)
        elif FLAG.match(line) and current:
            names.append(current)
    return names


def registry_findings(policy: dict, flagged: list[str]) -> list[str]:
    routes = policy.get("routes") if isinstance(policy, dict) else None
    routes = routes if isinstance(routes, dict) else {}
    findings = []
    for name in flagged:
        route = routes.get(name)
        if route is None:
            findings.append(f"{name}: mcp_edge_policy is true but the policy has no route for it")
        elif isinstance(route, dict) and not route.get("include"):
            findings.append(f"{name}: mcp_edge_policy is true but its allowlist is empty "
                            "(an application with nothing to expose gets no public MCP route; unset the flag)")
    return findings


def drift(pin: dict, producer: dict) -> list[str]:
    if pin == producer:
        return []
    findings = []
    a, b = pin.get("routes", {}), producer.get("routes", {})
    for name in sorted(set(a) | set(b)):
        if name not in a:
            findings.append(f"{name}: in the producer, not in the pin")
        elif name not in b:
            findings.append(f"{name}: in the pin, no longer in the producer")
        elif a[name] != b[name]:
            added = sorted(set(b[name]["include"]) - set(a[name]["include"]))
            removed = sorted(set(a[name]["include"]) - set(b[name]["include"]))
            findings.append(f"{name}: producer adds {added or '-'}, removes {removed or '-'}")
    return findings or ["the documents differ outside routes (version or mechanism)"]


def fetch_producer() -> dict:
    try:
        out = subprocess.run(["gh", "api", "-H", "Accept: application/vnd.github.raw", PRODUCER],
                             capture_output=True, text=True, check=True, timeout=60).stdout
        return json.loads(out)
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise SystemExit(f"cannot fetch the producer's policy with gh: {error}") from None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--pin", type=Path, default=PIN, help=argparse.SUPPRESS)
    parser.add_argument("--registry", type=Path, default=REGISTRY, help=argparse.SUPPRESS)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--against", type=Path, metavar="FILE", help="also compare the pin with this producer copy")
    group.add_argument("--fetch", action="store_true", help="compare with warehouse-docs main (needs gh)")
    group.add_argument("--refresh", type=Path, metavar="FILE", help="validate FILE and overwrite the pin with it")
    args = parser.parse_args(argv)

    if args.refresh:
        new = load(args.refresh)
        bad = validate(new)
        if bad:
            print("refusing to pin an invalid policy:\n  " + "\n  ".join(bad))
            return 1
        args.pin.write_text(args.refresh.read_text())
        print(f"pinned {args.refresh} -> {args.pin}")
        return 0

    pin = load(args.pin)
    findings = validate(pin) + registry_findings(pin, flagged_applications(args.registry))
    if args.against or args.fetch:
        producer = load(args.against) if args.against else fetch_producer()
        findings += [f"drift: {line}" for line in drift(pin, producer)]
    for line in findings:
        print(f"FAIL {line}")
    if not findings:
        routes = pin["routes"]
        print(f"ok: {len(routes)} route(s), {sum(len(r['include']) for r in routes.values())} tool(s)"
              + ("; no drift" if args.against or args.fetch else ""))
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
