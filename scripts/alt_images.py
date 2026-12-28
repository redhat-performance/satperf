#!/usr/bin/env python3
"""Run product containers from locally built "alt" images described by a manifest.

Each manifest entry names a quadlet service and the changes to bake into its
image (RPMs and/or PR diffs). For every entry this script:

  1. Resolves the base image the deployment would otherwise run, from the
     <service>.image quadlet and its .image.d drop-ins (so it follows
     satellitectl's product overrides), unless the entry pins `base`.
  2. Builds localhost/<service>:satperf-alt from it, skipping the build when an
     image with identical inputs (base digest + changes) already exists.
  3. Points the service at it with
     /etc/containers/systemd/<service>.image.d/20-satperf-alt-image.conf,
     which sorts after satellitectl's 10-product.conf and foremanctl's
     00-pull-always.conf, so its Image= and Policy=never win.

Drop-ins for services no longer in the manifest are removed, so an empty
manifest rolls everything back. Changed services that are running are
restarted; on a fresh install the deployment starts them.

Manifest (JSON or YAML list):
    [{"service": "candlepin",
      "rpms": ["https://rpms.example.com/tomcat-10.1.49-6.el10.noarch.rpm"],
      "apply_prs": {"targets": [...]},    # optional, apply_prs format
      "base": "...",                       # optional
      "tag": "localhost/candlepin:custom"}]  # optional

Usage:
    alt_images.py --manifest /tmp/alt-images.json \\
        --authfile /etc/foreman/registry-auth.json [--dry-run]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import logging
import re
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from build_patched_container_image import build_patched_image, ensure_base_image  # noqa: E402

QUADLET_ETC = Path("/etc/containers/systemd")
QUADLET_USR = Path("/usr/share/containers/systemd")
DROPIN_NAME = "20-satperf-alt-image.conf"
INPUTS_LABEL = "io.satperf.alt-image.inputs"
IMAGE_RE = re.compile(r"^\s*Image\s*=\s*(\S+)", re.MULTILINE)

log = logging.getLogger(__name__)


def load_manifest(path: str) -> list[dict]:
    text = Path(path).read_text()
    try:
        import yaml
        data = yaml.safe_load(text)
    except ImportError:
        data = json.loads(text)
    data = data or []
    if not isinstance(data, list):
        raise SystemExit(f"Manifest must be a list of entries, got {type(data).__name__}")
    for entry in data:
        if not entry.get("service"):
            raise SystemExit(f"Manifest entry without 'service': {entry}")
        if not (entry.get("rpms") or entry.get("apply_prs")):
            raise SystemExit(f"Manifest entry for {entry['service']} has neither 'rpms' nor 'apply_prs'")
    return data


def dropin_path(service: str) -> Path:
    return QUADLET_ETC / f"{service}.image.d" / DROPIN_NAME


def resolve_base(service: str) -> str | None:
    """Return the image the service would run without our drop-in."""
    units = [p for p in (QUADLET_USR / f"{service}.image", QUADLET_ETC / f"{service}.image") if p.is_file()]
    # systemd drop-in semantics: applied in filename order across directories,
    # a file in /etc masks the same name in /usr.
    dropins: dict[str, Path] = {}
    for directory in (QUADLET_USR / f"{service}.image.d", QUADLET_ETC / f"{service}.image.d"):
        if directory.is_dir():
            for conf in directory.glob("*.conf"):
                if conf.name != DROPIN_NAME:
                    dropins[conf.name] = conf
    image = None
    for path in units[-1:] + [dropins[name] for name in sorted(dropins)]:
        for match in IMAGE_RE.findall(path.read_text()):
            image = match
    return image


def run(cmd: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True)


def refresh_base(service: str, base: str, authfile: str | None) -> None:
    """Pull the base so a newer product image triggers a rebuild; tolerate an offline registry."""
    result = run(["podman", "pull", "-q"] + (["--authfile", authfile] if authfile else []) + [base])
    if result.returncode == 0:
        return
    if ensure_base_image(base, pull=False):
        log.warning("%s: cannot pull %s, using the local copy: %s", service, base, result.stderr.strip())
        return
    raise SystemExit(f"{service}: cannot pull base image {base}: {result.stderr.strip()}")


def image_digest(image: str) -> str | None:
    result = run(["podman", "image", "inspect", "--format", "{{.Digest}}", image])
    return result.stdout.strip() if result.returncode == 0 else None


def image_label(image: str, label: str) -> str | None:
    result = run(["podman", "image", "inspect", "--format", f'{{{{ index .Labels "{label}" }}}}', image])
    return result.stdout.strip() if result.returncode == 0 else None


def inputs_hash(entry: dict, base_digest: str) -> str:
    inputs = {"base": base_digest, "rpms": entry.get("rpms", []), "apply_prs": entry.get("apply_prs"),
              "entrypoint": entry.get("entrypoint"), "cmd": entry.get("cmd")}
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def dropin_content(tag: str) -> str:
    return f"[Image]\nImage={tag}\nPolicy=never\n"


def write_if_changed(path: Path, content: str) -> bool:
    if path.is_file() and path.read_text() == content:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(0o644)
    return True


def reconcile_entry(entry: dict, authfile: str | None, dry_run: bool) -> bool:
    """Build (if needed) and select the alt image for one service. Returns True if changed."""
    service = entry["service"]
    tag = entry.get("tag") or f"localhost/{service}:satperf-alt"
    base = entry.get("base") or resolve_base(service)
    if not base:
        raise SystemExit(f"{service}: cannot resolve a base image (no {service}.image quadlet); set 'base'")
    log.info("%s: base %s -> %s", service, base, tag)

    changes = {"rpms": entry.get("rpms", []), "apply_prs": entry.get("apply_prs"),
               "entrypoint": entry.get("entrypoint"), "cmd": entry.get("cmd")}

    if dry_run:
        ok = build_patched_image(base, tag, authfile=authfile, dry_run=True, **changes)
        if not ok:
            raise SystemExit(f"{service}: dry run failed")
        print(f"# would write {dropin_path(service)}:\n{dropin_content(tag)}")
        return False

    refresh_base(service, base, authfile)
    digest = image_digest(base)
    if not digest:
        raise SystemExit(f"{service}: cannot inspect base image {base}")

    wanted = inputs_hash(entry, digest)
    changed = False
    if image_label(tag, INPUTS_LABEL) == wanted:
        log.info("%s: %s is up to date", service, tag)
    else:
        if not build_patched_image(base, tag, labels={INPUTS_LABEL: wanted}, authfile=authfile, **changes):
            raise SystemExit(f"{service}: build of {tag} failed")
        changed = True
    if write_if_changed(dropin_path(service), dropin_content(tag)):
        log.info("%s: wrote %s", service, dropin_path(service))
        changed = True
    return changed


def prune(keep: set[str], dry_run: bool) -> set[str]:
    """Remove our drop-in from services not in the manifest."""
    removed = set()
    for path in QUADLET_ETC.glob(f"*.image.d/{DROPIN_NAME}"):
        service = path.parent.name.removesuffix(".image.d")
        if service in keep:
            continue
        log.info("%s: removing %s", service, path)
        if not dry_run:
            path.unlink()
        removed.add(service)
    return removed


def activate(services: set[str]) -> None:
    if run(["systemctl", "daemon-reload"]).returncode != 0:
        raise SystemExit("systemctl daemon-reload failed")
    for service in sorted(services):
        if run(["systemctl", "is-active", "--quiet", f"{service}.service"]).returncode != 0:
            log.info("%s: not running, the deployment will start it", service)
            continue
        log.info("%s: restarting", service)
        if run(["systemctl", "restart", f"{service}.service"]).returncode != 0:
            raise SystemExit(f"{service}: restart failed")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--manifest", required=True, help="JSON/YAML list of alt image entries")
    parser.add_argument("--authfile", help="Registry auth file for pulling base images")
    parser.add_argument("--dry-run", action="store_true", help="Show what would be built/written; change nothing")
    parser.add_argument("-v", "--verbose", action="store_true", help="Enable debug logging")
    args = parser.parse_args()

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(levelname)s: %(message)s", stream=sys.stderr)

    entries = load_manifest(args.manifest)
    if args.authfile and not Path(args.authfile).is_file():
        log.warning("Auth file %s not found; pulling anonymously", args.authfile)
        args.authfile = None

    changed = {e["service"] for e in entries if reconcile_entry(e, args.authfile, args.dry_run)}
    changed |= prune({e["service"] for e in entries}, args.dry_run)

    if changed and not args.dry_run:
        activate(changed)
    # Parsed by the alt_images role for changed_when.
    print(f"ALT_IMAGES_CHANGED={','.join(sorted(changed))}")


if __name__ == "__main__":
    main()
