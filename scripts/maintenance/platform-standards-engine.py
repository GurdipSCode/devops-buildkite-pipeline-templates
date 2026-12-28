#!/usr/bin/env python3
"""Explicit protected-main entry point for the existing standards engine in fleet sync.

The standalone standards-sync.py is unchanged. The bridge binds reports to the
real fleet pipeline slug and uses the engine's exact same approved_rows/apply
validation. No environment impersonation or alternate unapproved apply path.
"""
from __future__ import annotations

import argparse
import importlib.util
import os
import sys
from pathlib import Path

SLUG = "devops-platform-opentofu-sync"


def load_engine():
    path = Path(__file__).with_name("standards-sync.py")
    spec = importlib.util.spec_from_file_location("platform_shared_standards", path)
    if spec is None or spec.loader is None:
        raise RuntimeError("Existing standards engine not found.")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def identity(engine, commit: str, env: dict) -> dict:
    if (env.get("BUILDKITE") != "true"
            or env.get("BUILDKITE_BRANCH") != "main"
            or env.get("BUILDKITE_PULL_REQUEST") != "false"
            or env.get("BUILDKITE_PIPELINE_SLUG") != SLUG
            or env.get("BUILDKITE_COMMIT") != commit
            or not engine.COMMIT.fullmatch(commit)
            or not engine.UUID.fullmatch(env.get("BUILDKITE_BUILD_ID", ""))
            or not engine.UUID.fullmatch(env.get("BUILDKITE_JOB_ID", ""))):
        raise engine.SyncError("Only the registered protected-main fleet pipeline is authorised.")
    return {"schema_version": 1, "pipeline_slug": SLUG, "template_commit": commit,
            "build_id": env["BUILDKITE_BUILD_ID"]}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--commit", required=True)
    parser.add_argument("--work", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    sub = parser.add_subparsers(dest="phase", required=True)
    for action in ("scope", "preview"):
        p = sub.add_parser(action)
        p.add_argument("--mode", choices=["audit", "sync", "reconcile"], required=True)
        p.add_argument("--reconcile-paths", default="none")
        if action == "preview":
            p.add_argument("--providers", required=True)
    p = sub.add_parser("apply")
    p.add_argument("--approved", required=True, type=Path)
    p.add_argument("--checksum", required=True)
    p.add_argument("--preview-job-id", required=True)
    args = parser.parse_args()
    try:
        engine = load_engine()
        ident = identity(engine, args.commit, os.environ)
        permitted_steps = {
            "scope": {"platform-start"},
            "preview": {"platform-start", "platform-standards-preview", "platform-verify"},
            "apply": {"platform-standards-apply"},
        }
        if os.environ.get("BUILDKITE_STEP_KEY") not in permitted_steps[args.phase]:
            raise engine.SyncError("Standards action is not permitted in this fleet step.")
        if args.phase == "scope":
            engine.select_reconcile_paths(args.mode, args.reconcile_paths)
        elif args.phase == "preview":
            if args.providers == "all":
                raise engine.SyncError("Fleet provider selection must be frozen before standards preview.")
            engine.preview(args, ident)
        else:
            engine.apply(args, ident)
            receipt = engine.read_json(args.output.read_bytes())
            receipt["preview_job_id"] = args.preview_job_id
            engine.emit(args.output, receipt)
        return 0
    except Exception:
        # Do not expose paths, raw native output or environment credentials.
        print("Fleet standards engine rejected the operation. Check the protected build context, "
              "reconcile scope and installed standards engine.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
