#!/usr/bin/env python3
"""Every image pinned in terraform/targets/<target>.images.yaml must exist in ghcr.

WHAT: a pinned tag has no manifest in ghcr.io/iqvo/warehouse-infra/<name>.
WHY:  the standing rule is that every deploy uses an image that was built on GitHub (publish-images) and
      pinned by scripts/k3s-pin-images.sh. A hand-edited or stale pin otherwise fails late, as an
      ImagePullBackOff after the apply (INCIDENTS.md, 2026-12-05: a rule in prose is not a guard).
FIX:  run scripts/k3s-pin-images.sh <publish-images run id> for a run that built every image.

Missing tag (HTTP 404) is a hard failure. A network or registry error is a warning (an offline plan is
legitimate): the check says it could not verify and exits 0.

    python3 scripts/check-pinned-images.py [lock-file]      # default terraform/targets/k3s.images.yaml
"""
import json
import re
import sys
import subprocess
from pathlib import Path

REGISTRY = "ghcr.io"
PREFIX = "iqvo/warehouse-infra"
ACCEPT = ",".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def parse_lock(text):
    """The lock file is a fixed two-level shape written by k3s-pin-images.sh; stdlib only, no YAML parser."""
    pins, app, in_images = [], None, False
    for line in text.splitlines():
        if line.startswith("images:"):
            in_images = True
            continue
        if not in_images:
            continue
        m = re.match(r"^  ([a-z0-9-]+):\s*$", line)
        if m:
            app = m.group(1)
            continue
        m = re.match(r"^    (image|frontend):\s*(\S+)\s*$", line)
        if m and app:
            name = app if m.group(1) == "image" else f"{app}-frontend"
            pins.append((name, m.group(2).strip("\"'")))
    return pins


def _curl(args):
    """curl, not urllib: the system CA store works for curl, while a macOS python often has none."""
    try:
        out = subprocess.run(["curl", "-sS", "--max-time", "15", *args], capture_output=True, text=True)
    except FileNotFoundError as e:
        raise OSError("curl is not installed") from e
    if out.returncode != 0:
        raise OSError(out.stderr.strip() or f"curl exit {out.returncode}")
    return out.stdout


def head_manifest(name, tag):
    """Return the HTTP status of the manifest, or raise OSError when the registry cannot be reached."""
    repo = f"{PREFIX}/{name}"
    try:
        token = json.loads(_curl([f"https://{REGISTRY}/token?scope=repository:{repo}:pull"]))["token"]
    except (ValueError, KeyError) as e:
        raise OSError(f"no registry token: {e}") from e
    code = _curl(["-I", "-o", "/dev/null", "-w", "%{http_code}", "-H", f"Authorization: Bearer {token}",
                  "-H", f"Accept: {ACCEPT}", f"https://{REGISTRY}/v2/{repo}/manifests/{tag}"])
    return int(code or 0)


def check(pins, head=head_manifest):
    missing, unverified = [], []
    for name, tag in pins:
        try:
            status = head(name, tag)
        except OSError as e:
            unverified.append((name, tag, str(e)))
            continue
        if status == 404:
            missing.append((name, tag))
        elif status != 200:
            unverified.append((name, tag, f"HTTP {status}"))
    return missing, unverified


def main(argv):
    lock = Path(argv[1]) if len(argv) > 1 else Path(__file__).resolve().parent.parent / "terraform/targets/k3s.images.yaml"
    pins = parse_lock(lock.read_text())
    if not pins:
        print(f"check-pinned-images: no pins found in {lock}: refusing to pass an empty lock", file=sys.stderr)
        return 1
    missing, unverified = check(pins)
    if unverified:
        first = unverified[0]
        print(f"check-pinned-images: WARNING could not verify {len(unverified)} of {len(pins)} pins "
              f"(first: {first[0]}:{first[1]}: {first[2][:120]}); is the registry reachable?", file=sys.stderr)
    if missing:
        for name, tag in missing:
            print(f"check-pinned-images: {REGISTRY}/{PREFIX}/{name}:{tag} does not exist.", file=sys.stderr)
        print("WHY: every deployed image must have been built by publish-images and pinned from that run. "
              "FIX: scripts/k3s-pin-images.sh <run id of a publish-images run that built every image>.", file=sys.stderr)
        return 1
    print(f"check-pinned-images: {len(pins) - len(unverified)}/{len(pins)} pinned images exist in ghcr")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
