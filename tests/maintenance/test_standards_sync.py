"""Offline tests; no Vault, GitHub or Buildkite credentials needed."""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location(
    "standards_sync", ROOT / "scripts/maintenance/standards-sync.py")
s = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = s
spec.loader.exec_module(s)
BASE = "a" * 40
PIN = "b" * 40
NEW_PIN = "c" * 40
JOB = "12345678-1234-1234-1234-123456789abc"


def snapshot(files):
    blobs = {p: v if isinstance(v, s.Blob) else s.Blob("100644", v)
             for p, v in files.items()}
    return s.Snapshot({p: (v.mode, p) for p, v in blobs.items()},
                      lambda p: blobs[p].data)


def central():
    files = {s.CONFIG: (ROOT / s.CONFIG).read_bytes(),
             s.OVERRIDES: (ROOT / s.OVERRIDES).read_bytes()}
    files.update({f"{s.TEMPLATE_DIR}/{p}": (ROOT / s.TEMPLATE_DIR / p).read_bytes()
                  for p in s.ALLOWED})
    return files


def standards():
    return s.load_standards(snapshot(central()), PIN)


def plan(files, wanted=None):
    return s.plan_repository(snapshot(files), "checkly", BASE, wanted or standards())


def after(files, result):
    return {**files, **result.changes}


class PlanningTests(unittest.TestCase):
    def test_initial_rollout_and_allowlist(self):
        files = {"main.tf": b"terraform {}", ".buildkite/service.json": b"{}"}
        result = plan(files)
        self.assertEqual(result.row["status"], "WouldCreatePR")
        self.assertEqual(set(result.changes), set(s.ALLOWED) - {".mergify.yml"} | {s.MANIFEST})
        self.assertTrue(result.row["deferred"])
        self.assertNotIn("main.tf", result.changes)
        self.assertNotIn(".buildkite/service.json", result.changes)

    def test_repeat_is_idempotent(self):
        files = after({}, plan({}))
        wanted = standards()
        wanted.commit = NEW_PIN
        second = plan(files, wanted)
        self.assertEqual(second.row["status"], "Deferred")
        self.assertEqual(second.changes, {})
        self.assertEqual(second.row["current_standards_commit"], PIN)

    def test_adopt_identical_crlf_and_preserve_docs(self):
        original = standards().files[".coderabbit.yaml"].replace(b"\n", b"\r\n")
        files = {".coderabbit.yaml": original, "docs/operations.md": b"my docs",
                 ".github/CODEOWNERS": b"* @local"}
        result = plan(files)
        self.assertEqual(result.row["status"], "WouldCreatePR")
        for path in files:
            self.assertNotIn(path, result.changes)
        record = s.read_json(result.changes[s.MANIFEST].data)
        self.assertIn(".coderabbit.yaml", record["managed_files"])

    def test_unadopted_custom_file_blocks_repository(self):
        result = plan({".coderabbit.yaml": b"custom: true"})
        self.assertEqual(result.row["status"], "Conflict")
        self.assertEqual(result.changes, {})
        self.assertEqual(result.row["conflicts"][0]["path"], ".coderabbit.yaml")

    def test_managed_update_and_local_drift(self):
        files = after({}, plan({}))
        wanted = standards()
        wanted.commit = NEW_PIN
        wanted.files[".coderabbit.yaml"] += b"\n# reviewed update\n"
        result = plan(files, wanted)
        self.assertEqual(result.row["status"], "WouldCreatePR")
        self.assertIn(".coderabbit.yaml", result.changes)
        self.assertEqual(s.read_json(result.changes[s.MANIFEST].data)["standards_commit"], NEW_PIN)
        files[".coderabbit.yaml"] = b"custom: true"
        self.assertEqual(plan(files, wanted).row["status"], "Conflict")

    def test_ignore_preserves_local_bytes_and_updates_block(self):
        local = b"# local\r\nfoo/\r\n!bar\r\n"
        result = plan({".gitignore": local})
        content = result.changes[".gitignore"].data
        self.assertTrue(content.endswith(local))
        files = after({".gitignore": local}, result)
        wanted = standards()
        wanted.commit = NEW_PIN
        wanted.files[".gitignore"] += b"\nnew-rule\n"
        updated = plan(files, wanted).changes[".gitignore"].data
        self.assertTrue(updated.endswith(local))
        self.assertIn(b"new-rule", updated)
        files[".gitignore"] = content.replace(s.BEGIN + b"\n", s.BEGIN + b"\ncustom\n")
        self.assertEqual(plan(files, wanted).row["status"], "Conflict")

    def test_matching_ignore_is_not_duplicated(self):
        template = standards().files[".gitignore"]
        result = plan({".gitignore": template})
        self.assertEqual(result.changes[".gitignore"].data, s.desired_block(template))

    def test_deleted_file_is_conflict(self):
        files = after({}, plan({}))
        del files[".coderabbit.yaml"]
        self.assertEqual(plan(files).row["status"], "Conflict")

    def test_alternate_config_deferred(self):
        result = plan({".github/renovate.json": b"{}"})
        self.assertNotIn("renovate.json", result.changes)
        self.assertTrue(any(x["path"] == "renovate.json" for x in result.row["deferred"]))

    def test_preserve_alternative_repo_ownership(self):
        result = plan({"CODEOWNERS": b"* @existing-owner",
                       ".github/PULL_REQUEST_TEMPLATE/bug.md": b"bug template"})
        self.assertNotIn(".github/CODEOWNERS", result.changes)
        self.assertNotIn(".github/pull_request_template.md", result.changes)

    def test_render_mergify_only_with_exact_check_names(self):
        wanted = standards()
        name = "Buildkite / validate #1"
        wanted.overrides["checkly"] = {"buildkite_validation_checks": [name]}
        result = plan({}, wanted)
        content = result.changes[".mergify.yml"].data.decode()
        self.assertNotIn(s.PLACEHOLDER, content)
        lines = [line.strip()[2:] for line in content.splitlines()
                 if line.strip().startswith('- "check-success =')]
        self.assertEqual([json.loads(line) for line in lines], [f"check-success = {name}"] * 2)

    def test_symlink_and_case_collisions(self):
        for files in [{".GITHUB/other.txt": b"x"},
                      {".github": s.Blob("120000", b"../elsewhere")},
                      {".CODERABBIT.YAML": b"x"},
                      {".platform": b"obstruction"}]:
            with self.subTest(files=files):
                self.assertEqual(plan(files).row["status"], "Conflict")

    def test_reject_unsafe_central_inventory(self):
        files = central()
        manifest = s.read_json(files[s.CONFIG])
        manifest["files"].append({"path": "main.tf", "mode": "managed"})
        files[s.CONFIG] = s.json_bytes(manifest)
        with self.assertRaises(s.SyncError):
            s.load_standards(snapshot(files), PIN)

    def test_malformed_approval_and_audit_rejected(self):
        ident = {"build_id": JOB, "template_commit": PIN,
                 "pipeline_slug": s.SLUG, "schema_version": 1}
        row = plan({}).row
        doc = {**ident, "preview_job_id": JOB, "mode": "sync",
               "preview_failed": False, "rows": [row]}
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp) / "approved.json"
            file.write_bytes(s.json_bytes(doc))
            actual = s.digest(file.read_bytes())
            self.assertEqual(s.approved_rows(file, actual, JOB, ident), [row])
            with self.assertRaises(s.SyncError):
                s.approved_rows(file, "0" * 64, JOB, ident)
            for bad in [{**doc, "mode": "audit"}, {**doc, "rows": [row, row]},
                        {**doc, "build_id": "bad"}, {**doc, "preview_failed": True}]:
                file.write_bytes(s.json_bytes(bad))
                with self.assertRaises(s.SyncError):
                    s.approved_rows(file, s.digest(file.read_bytes()), JOB, ident)

    def test_apply_detects_drift_before_any_publish(self):
        wanted = standards()
        first = s.plan_repository(snapshot({}), "checkly", BASE, wanted)
        second = s.plan_repository(snapshot({}), "axiom", BASE, wanted)
        changed = s.plan_repository(snapshot({}), "axiom", "d" * 40, wanted)
        ident = {"build_id": JOB, "template_commit": PIN,
                 "pipeline_slug": s.SLUG, "schema_version": 1}
        doc = {**ident, "preview_job_id": JOB, "mode": "sync",
               "preview_failed": False, "rows": [first.row, second.row]}
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp)
            approved = path / "approved.json"
            approved.write_bytes(s.json_bytes(doc))
            args = SimpleNamespace(approved=approved, checksum=s.digest(approved.read_bytes()),
                                   preview_job_id=JOB, work=path, commit=PIN, output=path / "output.json")
            with patch.dict(os.environ, {"BUILDKITE_JOB_ID": JOB}), \
                    patch.object(s, "load_reviewed_standards", return_value=wanted), \
                    patch.object(s, "inspect", side_effect=[first, changed]), \
                    patch.object(s, "publish") as publish:
                s.apply(args, ident)
                publish.assert_not_called()
                self.assertTrue(s.read_json(args.output.read_bytes())["failed"])


class LocalGitTests(unittest.TestCase):
    def test_tree_changes_only_allowlisted_paths(self):
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp)
            def git(*args):
                return subprocess.check_output(["git", "-C", str(repo), *args],
                                               stderr=subprocess.STDOUT).decode().strip()
            git("init", "-b", "main")
            git("config", "user.name", "Standards Tests")
            git("config", "user.email", "standards@example.invalid")
            git("config", "commit.gpgsign", "false")
            (repo / "main.tf").write_text("terraform {}")
            git("add", "main.tf")
            git("commit", "-m", "seed")
            base = git("rev-parse", "HEAD")
            result = s.plan_repository(s.git_snapshot(repo, base), "checkly", base, standards())
            tree = s.create_tree(repo, base, result.changes)
            self.assertEqual(git("show", f"{tree}:main.tf"), "terraform {}")
            self.assertEqual(set(git("diff", "--name-only", base, tree).splitlines()), set(result.changes))
            self.assertFalse((repo / ".coderabbit.yaml").exists())
            with self.assertRaises(s.SyncError):
                s.create_tree(repo, base, {"main.tf": s.Blob("100644", b"modified")})


if __name__ == "__main__":
    unittest.main()
