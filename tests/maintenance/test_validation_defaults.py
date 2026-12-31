"""Offline regression tests for versioned defaults and safe rollout."""
import importlib.util
import unittest
from pathlib import Path
import sys

from test_standards_sync import s, ROOT, BASE, PIN, central, snapshot, plan, after

migration_spec = importlib.util.spec_from_file_location(
    "configure_defaults", ROOT / "scripts/maintenance/configure-validation-defaults.py")
migration = importlib.util.module_from_spec(migration_spec)
sys.modules[migration_spec.name] = migration
migration_spec.loader.exec_module(migration)


def v2(kind, overrides=None):
    return {"schema_version": 2,
            "defaults": {"buildkite_validation_checks": [s.VALIDATION_CONTEXT[kind]]},
            "providers": overrides or {}}


def central_v2(kind, overrides=None):
    files = central()
    if kind == "module":
        for p in s.MODULE_SPECIFIC:
            files[f"{s.MODULE_TEMPLATE_DIR}/{p}"] = (ROOT / s.MODULE_TEMPLATE_DIR / p).read_bytes()
    config_name = s.MODULE_OVERRIDES if kind == "module" else s.OVERRIDES
    files[config_name] = s.json_bytes(v2(kind, overrides))
    template = f"templates/{kind}/{s.VALIDATION_FILE[kind]}"
    files[template] = (ROOT / template).read_bytes()
    return files, template


def defaults(kind, overrides=None):
    files, template = central_v2(kind, overrides)
    return s.load_standards(snapshot(files), PIN, kind), {
        s.VALIDATION_FILE[kind]: files[template]
    }


class ValidationDefaultTests(unittest.TestCase):
    def test_both_families_inherit_without_per_repo_overrides(self):
        for kind in ("service", "module"):
            with self.subTest(kind=kind):
                wanted, repo = defaults(kind)
                for name in ("checkly", "github", "arbitrary-new-module"):
                    result = s.plan_repository(snapshot(repo), name, BASE, wanted)
                    self.assertEqual(result.row["status"], "WouldCreatePR")
                    content = result.changes[".mergify.yml"].data
                    condition = f"check-success = {s.VALIDATION_CONTEXT[kind]}".encode()
                    self.assertEqual(content.count(condition), 2)
                    self.assertNotIn(s.VALIDATION_FILE[kind], result.changes)
                    self.assertNotIn(s.PLACEHOLDER.encode(), content)
                    self.assertFalse(any(x["path"] == ".mergify.yml" for x in result.row["deferred"]))

    def test_defer_if_pipeline_not_synced_and_preserve_existing_mergify(self):
        wanted, repo = defaults("module")
        local = {".mergify.yml": b"custom: true"}
        for files in (local, {**local, s.VALIDATION_FILE["module"]: b"old pipeline"}):
            result = plan(files, wanted, frozenset({".mergify.yml"}))
            self.assertNotIn(".mergify.yml", result.changes)
            self.assertTrue(any(x["path"] == ".mergify.yml" and "sync and merge" in x["reason"]
                                for x in result.row["deferred"]))

    def test_matching_template_accepts_crlf_and_is_idempotent(self):
        wanted, repo = defaults("service")
        repo = {p: data.replace(b"\n", b"\r\n") for p, data in repo.items()}
        result = plan(repo, wanted)
        self.assertIn(".mergify.yml", result.changes)
        self.assertEqual(plan(after(repo, result), wanted).changes, {})

    def test_explicit_override_replaces_default_and_supports_custom_pipeline(self):
        override = {"checkly": {"buildkite_validation_checks": ["buildkite/custom", "GitGuardian"]}}
        wanted, _ = defaults("module", override)
        result = plan({}, wanted)
        content = result.changes[".mergify.yml"].data
        self.assertEqual(content.count(b"check-success = buildkite/custom"), 2)
        self.assertEqual(content.count(b"check-success = GitGuardian"), 2)
        self.assertNotIn(b"check-success = buildkite/opentofu-module-validation", content)

    def test_v1_stays_compatible(self):
        checks, overrides = s.parse_validation_config(
            {"schema_version": 1, "providers": {"checkly": {"buildkite_validation_checks": ["old"]}}}, "module")
        self.assertEqual(checks, ())
        self.assertEqual(overrides["checkly"]["buildkite_validation_checks"], ["old"])

    def test_wrong_family_and_invalid_config_rejected(self):
        for config in (
            v2("module"), {"schema_version": 2, "providers": {}},
            {"schema_version": 2, "defaults": {"buildkite_validation_checks": []}, "providers": {}},
            {**v2("service"), "unexpected": True},
        ):
            with self.subTest(config=config), self.assertRaises(s.SyncError):
                s.parse_validation_config(config, "service")

    def test_missing_or_incorrect_notification_in_central_fails_closed(self):
        files, template = central_v2("service")
        del files[template]
        with self.assertRaises(s.SyncError):
            s.load_standards(snapshot(files), PIN, "service")
        files[template] = b"steps: []\n"
        with self.assertRaises(s.SyncError):
            s.load_standards(snapshot(files), PIN, "service")

    def test_update_tracked_mergify_without_reconcile(self):
        old = s.load_standards(snapshot(central()), PIN)
        old.overrides["checkly"] = {"buildkite_validation_checks": ["buildkite/old"]}
        wanted, repo = defaults("service")
        first = plan(repo, old)
        result = plan(after(repo, first), wanted)
        self.assertIn(".mergify.yml", result.changes)
        self.assertEqual(next(f["action"] for f in result.row["files"] if f["path"] == ".mergify.yml"), "Update")

    def test_migration_preserves_overrides_and_is_idempotent(self):
        providers = {"checkly": {"buildkite_validation_checks": ["my-existing-check"]}}
        for kind in ("service", "module"):
            initial = {"schema_version": 1, "providers": providers}
            result = migration.migrate(initial, kind)
            self.assertEqual(result, v2(kind, providers))
            self.assertEqual(migration.migrate(result, kind), result)
            self.assertEqual(initial["schema_version"], 1)
