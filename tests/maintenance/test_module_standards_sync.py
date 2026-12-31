"""Offline regression tests for module repository selection and approvals."""
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from test_standards_sync import s, ROOT, BASE, PIN, JOB, central, snapshot, plan, after


def module_standards():
    files = central()
    files[s.MODULE_OVERRIDES] = s.json_bytes({"schema_version": 1, "providers": {}})
    for path in s.MODULE_SPECIFIC:
        files[f"{s.MODULE_TEMPLATE_DIR}/{path}"] = (ROOT / s.MODULE_TEMPLATE_DIR / path).read_bytes()
    return s.load_standards(snapshot(files), PIN, "module")


class ModuleStandardsTests(unittest.TestCase):
    def test_all_scopes_repository_family_even_with_same_suffix(self):
        rows = [
            {"name": prefix + name, "nameWithOwner": f"{s.OWNER}/{prefix}{name}"}
            for prefix, name in [(s.PREFIX, "checkly"), (s.MODULE_PREFIX, "checkly"),
                                 (s.MODULE_PREFIX, "network"), (s.PREFIX, "github")]
        ]
        with patch.object(s, "gh_json", return_value=rows):
            self.assertEqual(s.discover(None, "module"), ["checkly", "network"])
            self.assertEqual(s.discover(None, "service"), ["checkly", "github"])

    def test_module_files_and_idempotency(self):
        wanted = module_standards()
        result = plan({"main.tf": b"terraform {}"}, wanted)
        self.assertEqual(result.row["repository"], f"{s.OWNER}/{s.MODULE_PREFIX}checkly")
        self.assertEqual(result.row["status"], "WouldCreatePR")
        self.assertNotIn("main.tf", result.changes)
        self.assertNotIn(".buildkite/pipeline.yml", result.changes)
        self.assertNotIn(".mergify.yml", result.changes)  # no reviewed module check names
        self.assertIn(b"consumer", result.changes["docs/architecture.md"].data)
        record = s.read_json(result.changes[s.MANIFEST].data)
        self.assertEqual(record["repository_type"], "module")
        self.assertEqual(plan(after({}, result), wanted).changes, {})

    def test_cross_family_manifest_conflicts(self):
        self.assertEqual(plan(after({}, plan({})), module_standards()).row["status"], "Conflict")
        self.assertEqual(plan(after({}, plan({}, module_standards()))).row["status"], "Conflict")

    def test_approval_binds_family_and_repository(self):
        row = plan({}, module_standards()).row
        ident = {"schema_version": 1, "template_commit": PIN}
        report = {**ident, "repository_type": "module", "preview_job_id": JOB,
                  "mode": "sync", "reconcile_paths": [], "preview_failed": False, "rows": [row]}
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "approved.json"
            def approved(family):
                path.write_bytes(s.json_bytes(report))
                return s.approved_rows(path, s.digest(path.read_bytes()), JOB, ident, family)
            self.assertEqual(approved("module")[0], [row])
            with self.assertRaises(s.SyncError):
                approved("service")
            row["repository"] = f"{s.OWNER}/{s.PREFIX}checkly"
            with self.assertRaises(s.SyncError):
                approved("module")

    def test_family_validation(self):
        with self.assertRaises(s.SyncError):
            s.discover(["checkly"], "anything")
