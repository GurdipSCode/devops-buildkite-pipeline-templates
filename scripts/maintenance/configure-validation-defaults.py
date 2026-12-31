#!/usr/bin/env python3
"""Local, reviewable v1 -> v2 standards configuration migration.

No GitHub, Buildkite or Vault calls. Defaults to dry-run. Keeps explicit overrides.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
from pathlib import Path
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "_standards_config_engine", Path(__file__).with_name("standards-sync.py")
)
engine = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = engine
SPEC.loader.exec_module(engine)


def migrate(config: object, repository_type: str) -> dict:
    _, overrides = engine.parse_validation_config(config, repository_type)
    result = {
        "schema_version": 2,
        "defaults": {
            "buildkite_validation_checks": [engine.VALIDATION_CONTEXT[repository_type]]
        },
        "providers": overrides,
    }
    engine.parse_validation_config(result, repository_type)
    return result


def save(path: Path, content: bytes) -> None:
    # Replace the local file atomically, not a partially written JSON document.
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".validation-defaults-",
                                     delete=False) as handle:
        temp = Path(handle.name)
        handle.write(content)
    try:
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository-type", required=True,
                        choices=["service", "module", "all"])
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    kinds = ("service", "module") if args.repository_type == "all" else (args.repository_type,)
    plans = []
    try:
        for kind in kinds:
            rel = engine.MODULE_OVERRIDES if kind == "module" else engine.OVERRIDES
            path = ROOT / rel
            if path.is_symlink() or not path.is_file():
                raise engine.SyncError(f"Missing or unsafe configuration file: {rel}")
            original = path.read_bytes()
            config = engine.read_json(original)
            wanted = migrate(config, kind)
            changed = wanted != config
            plans.append((path, original, engine.json_bytes(wanted), changed))
            print(f"[{'PLAN' if changed else 'CURRENT'}] {rel}: "
                  f"{len(wanted['providers'])} explicit overrides preserved.")
        if not args.apply:
            print("[DRY RUN] No files changed. Re-run with --apply after validation rollout.")
            return 0
        # Check the complete set before making changes.
        for path, original, _, _ in plans:
            if path.read_bytes() != original:
                raise engine.SyncError("Configuration changed since planning. Retry.")
        for path, _, desired, changed in plans:
            if changed:
                save(path, desired)
                print(f"[OK] Updated {path.relative_to(ROOT)}")
        print("Review git diff, then commit the configuration in a reviewed PR.")
        return 0
    except (engine.SyncError, OSError) as exc:
        print(f"Configuration migration failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
