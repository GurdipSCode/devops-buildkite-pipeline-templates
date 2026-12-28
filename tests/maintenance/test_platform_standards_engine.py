"""Offline fleet bridge checks; no GitHub, Vault, or Buildkite access."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch, Mock

ROOT = Path(__file__).resolve().parents[2]
BRIDGE = ROOT / "scripts/maintenance/platform-standards-engine.py"
spec = importlib.util.spec_from_file_location("fleet_bridge_test", BRIDGE)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)
COMMIT = "a" * 40
JOB = "12345678-1234-1234-1234-123456789abc"
BUILD = "22345678-1234-1234-1234-123456789abc"
ENV = {
    "BUILDKITE": "true", "BUILDKITE_BRANCH": "main",
    "BUILDKITE_PULL_REQUEST": "false", "BUILDKITE_PIPELINE_SLUG": bridge.SLUG,
    "BUILDKITE_COMMIT": COMMIT, "BUILDKITE_BUILD_ID": BUILD,
    "BUILDKITE_JOB_ID": JOB, "BUILDKITE_STEP_KEY": "platform-start",
}


class FleetBridgeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.engine = bridge.load_engine()

    def test_identity_uses_actual_fleet_slug(self):
        self.assertEqual(bridge.identity(self.engine, COMMIT, ENV), {
            "schema_version": 1, "pipeline_slug": bridge.SLUG,
            "template_commit": COMMIT, "build_id": BUILD,
        })
        self.assertNotEqual(self.engine.SLUG, bridge.SLUG)

    def test_rejects_standalone_slug_and_untrusted_context(self):
        for key, bad in [
            ("BUILDKITE_PIPELINE_SLUG", self.engine.SLUG),
            ("BUILDKITE_BRANCH", "feature"), ("BUILDKITE_PULL_REQUEST", "42"),
            ("BUILDKITE_COMMIT", "b" * 40), ("BUILDKITE_BUILD_ID", "bad"),
            ("BUILDKITE_JOB_ID", ""), ("BUILDKITE", "false"),
        ]:
            with self.subTest(key=key):
                with self.assertRaises(self.engine.SyncError):
                    bridge.identity(self.engine, COMMIT, {**ENV, key: bad})

    def run_cli(self, *args, step="platform-start"):
        with tempfile.TemporaryDirectory() as temp:
            env = {**os.environ, **ENV, "BUILDKITE_STEP_KEY": step}
            argv = [sys.executable, "-I", "-B", str(BRIDGE),
                    "--commit", COMMIT, "--work", temp,
                    "--output", str(Path(temp) / "report.json"), *args]
            return subprocess.run(argv, env=env, capture_output=True, text=True, timeout=15)

    def test_scope_accepts_only_existing_allowlist(self):
        self.assertEqual(self.run_cli("scope", "--mode", "reconcile",
                                     "--reconcile-paths", ".coderabbit.yaml").returncode, 0)
        self.assertNotEqual(self.run_cli("scope", "--mode", "reconcile",
                                       "--reconcile-paths", ".buildkite/pipeline.yml").returncode, 0)

    def test_wrong_step_cannot_apply_standards(self):
        proc = self.run_cli("apply", "--approved", "not-used.json",
                            "--checksum", "b" * 64, "--preview-job-id", JOB)
        self.assertNotEqual(proc.returncode, 0)

    def test_fleet_standards_preview_cannot_rediscover_all(self):
        self.assertNotEqual(self.run_cli("preview", "--mode", "sync",
                                        "--providers", "all").returncode, 0)

    def test_apply_receipt_binds_original_preview(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "report.json"
            engine = self.engine
            def fake_apply(args, ident):
                engine.emit(args.output, {**ident, "apply_job_id": JOB,
                                          "failed": False, "rows": []})
            argv = ["bridge", "--commit", COMMIT, "--work", temp,
                    "--output", str(out), "apply", "--approved", "unused",
                    "--checksum", "b" * 64, "--preview-job-id", BUILD]
            with patch.object(bridge, "load_engine", return_value=engine), \
                    patch.object(engine, "apply", side_effect=fake_apply) as apply_mock, \
                    patch.dict(os.environ, {**ENV, "BUILDKITE_STEP_KEY": "platform-standards-apply"}, clear=True), \
                    patch.object(sys, "argv", argv):
                self.assertEqual(bridge.main(), 0)
                apply_mock.assert_called_once()
            self.assertEqual(engine.read_json(out.read_bytes())["preview_job_id"], BUILD)


if __name__ == "__main__":
    unittest.main()
