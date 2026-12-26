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
             s.OVERRIDES: s.json_bytes({"schema_version": 1, "providers": {}})}
    files.update({f"{s.TEMPLATE_DIR}/{p}": (ROOT / s.TEMPLATE_DIR / p).read_bytes()
                  for p in s.ALLOWED})
    return files


def standards():
    return s.load_standards(snapshot(central()), PIN)


def plan(files, wanted=None, scope=frozenset()):
    return s.plan_repository(snapshot(files), "checkly", BASE, wanted or standards(), scope)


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
        doc = {**ident, "preview_job_id": JOB, "mode": "sync", "reconcile_paths": [],
               "preview_failed": False, "rows": [row]}
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp) / "approved.json"
            file.write_bytes(s.json_bytes(doc))
            actual = s.digest(file.read_bytes())
            self.assertEqual(s.approved_rows(file, actual, JOB, ident), ([row], frozenset(), "sync"))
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
        doc = {**ident, "preview_job_id": JOB, "mode": "sync", "reconcile_paths": [],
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



class ReconcileTests(unittest.TestCase):
    def test_reconcile_unadopted_and_followup_sync(self):
        files = {".coderabbit.yaml": b"custom: true", "main.tf": b"terraform {}",
                 ".github/CODEOWNERS": b"* @realowner", "docs/architecture.md": b"my architecture",
                 "CHANGELOG.md": b"# Changelog"}
        wanted = standards()
        self.assertEqual(plan(files).row["status"], "Conflict")
        result = plan(files, wanted, s.RECONCILABLE)
        self.assertEqual(result.row["status"], "WouldCreatePR")
        self.assertEqual(result.changes[".coderabbit.yaml"].data, wanted.files[".coderabbit.yaml"])
        change = next(x for x in result.row["files"] if x["path"] == ".coderabbit.yaml")
        self.assertEqual(change["action"], "ReconcileReplace")
        self.assertEqual(change["before_sha256"], s.digest(files[".coderabbit.yaml"]))
        self.assertIn("reconcile_reason", change)
        for path in ("main.tf", ".github/CODEOWNERS", "docs/architecture.md", "CHANGELOG.md"):
            self.assertNotIn(path, result.changes)
        merged = after(files, result)
        self.assertEqual(plan(merged).changes, {})
        self.assertEqual(plan(merged).row["status"], "Deferred")  # Mergify not configured.

    def test_scope_blocks_unselected_conflict(self):
        files = {".coderabbit.yaml": b"x", "cliff.toml": b"y"}
        result = plan(files, scope=frozenset({".coderabbit.yaml"}))
        self.assertEqual(result.row["status"], "Conflict")
        self.assertEqual(result.changes, {})
        self.assertEqual([x["path"] for x in result.row["conflicts"]], ["cliff.toml"])

    def test_reconcile_tracked_drift_and_removed_file(self):
        files = after({}, plan({}))
        files[".coderabbit.yaml"] = b"local edit"
        del files["cliff.toml"]
        result = plan(files, scope=frozenset({".coderabbit.yaml", "cliff.toml"}))
        self.assertEqual(result.row["status"], "WouldCreatePR")
        actions = {x["path"]: x["action"] for x in result.row["files"]}
        self.assertEqual(actions[".coderabbit.yaml"], "ReconcileReplace")
        self.assertEqual(actions["cliff.toml"], "ReconcileRestore")

    def test_reconcile_gitignore_preserves_bytes_outside_section(self):
        local_before = b"# local first\r\n"
        local_after = b"!local-override\r\n"
        block = s.desired_block(standards().files[".gitignore"]).replace(s.BEGIN + b"\n", s.BEGIN + b"\nmodified\n")
        files = {".gitignore": local_before + block + local_after}
        self.assertEqual(plan(files).row["status"], "Conflict")
        result = plan(files, scope=frozenset({".gitignore"}))
        self.assertEqual(result.changes[".gitignore"].data,
                         local_before + s.desired_block(standards().files[".gitignore"]) + local_after)
        self.assertEqual(next(x["action"] for x in result.row["files"] if x["path"] == ".gitignore"),
                         "ReconcileMergeSection")

    def test_removed_ignore_section_restored_without_losing_local_rules(self):
        files = after({}, plan({}))
        files[".gitignore"] = b"local-file\r\n!keep-this\r\n"
        result = plan(files, scope=frozenset({".gitignore"}))
        self.assertTrue(result.changes[".gitignore"].data.endswith(files[".gitignore"]))

    def test_malformed_ignore_and_symlink_conflicts_never_overridden(self):
        for files in [
            {".gitignore": s.BEGIN + b"\nno closing marker\n"},
            {".gitignore": b" " + s.BEGIN + b"\n"},
            {".coderabbit.yaml": s.Blob("120000", b"elsewhere")},
            {".CODERABBIT.YAML": b"collision"},
            {s.MANIFEST: b'{"schema_version": 99}'},
        ]:
            with self.subTest(files=files):
                result = plan(files, scope=s.RECONCILABLE)
                self.assertEqual(result.row["status"], "Conflict")
                self.assertEqual(result.changes, {})

    def test_alternative_config_preserved_and_mergify_deferred(self):
        files = {".gitguardian.yml": b"old config", ".mergify.yml": b"existing"}
        result = plan(files, scope=s.RECONCILABLE)
        self.assertNotIn(".gitguardian.yaml", result.changes)
        self.assertNotIn(".gitguardian.yml", result.changes)
        self.assertNotIn(".mergify.yml", result.changes)
        self.assertEqual({d["path"] for d in result.row["deferred"]}, {".gitguardian.yaml", ".mergify.yml"})

    def test_mergify_reconciled_only_with_verified_context(self):
        wanted = standards()
        wanted.overrides["checkly"] = {"buildkite_validation_checks": ["Buildkite / validate"]}
        result = plan({".mergify.yml": b"custom"}, wanted, frozenset({".mergify.yml"}))
        self.assertIn(b"check-success = Buildkite / validate", result.changes[".mergify.yml"].data)
        self.assertNotIn(s.PLACEHOLDER.encode(), result.changes[".mergify.yml"].data)

    def test_scope_rejects_unsafe_paths_and_other_modes(self):
        self.assertEqual(s.select_reconcile_paths("reconcile", "all"), s.RECONCILABLE)
        self.assertEqual(s.select_reconcile_paths("reconcile", "cliff.toml, .coderabbit.yaml"),
                         frozenset({"cliff.toml", ".coderabbit.yaml"}))
        for mode, paths in [
            ("sync", "all"), ("audit", "cliff.toml"), ("reconcile", "main.tf"),
            ("reconcile", ".github/CODEOWNERS"), ("reconcile", "CHANGELOG.md"),
            ("reconcile", "../.gitignore"), ("reconcile", "all,cliff.toml"),
            ("reconcile", "cliff.toml,cliff.toml"), ("reconcile", "none"),
        ]:
            with self.subTest(mode=mode, paths=paths), self.assertRaises(s.SyncError):
                s.select_reconcile_paths(mode, paths)

    def test_approved_scope_bound_to_preview_and_revalidated(self):
        wanted = standards()
        scope = frozenset({".coderabbit.yaml"})
        planned = plan({".coderabbit.yaml": b"old"}, wanted, scope)
        ident = {"build_id": JOB, "template_commit": PIN,
                 "pipeline_slug": s.SLUG, "schema_version": 1}
        doc = {**ident, "preview_job_id": JOB, "mode": "reconcile",
               "reconcile_paths": sorted(scope), "preview_failed": False, "rows": [planned.row]}
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            file = directory / "approved.json"
            file.write_bytes(s.json_bytes(doc))
            checksum = s.digest(file.read_bytes())
            self.assertEqual(s.approved_rows(file, checksum, JOB, ident), ([planned.row], scope, "reconcile"))
            for bad in [{**doc, "mode": "sync", "reconcile_paths": []},
                        {**doc, "reconcile_paths": ["cliff.toml"]},
                        {**doc, "reconcile_paths": ["main.tf"]}]:
                file.write_bytes(s.json_bytes(bad))
                with self.assertRaises(s.SyncError):
                    s.approved_rows(file, s.digest(file.read_bytes()), JOB, ident)
            file.write_bytes(s.json_bytes(doc))
            planned.repo = directory
            args = SimpleNamespace(approved=file, checksum=checksum, preview_job_id=JOB,
                                   work=directory, commit=PIN, output=directory / "result.json")
            with patch.dict(os.environ, {"BUILDKITE_JOB_ID": JOB}), \
                    patch.object(s, "load_reviewed_standards", return_value=wanted), \
                    patch.object(s, "inspect", return_value=planned) as inspect, \
                    patch.object(s, "verify_main"), \
                    patch.object(s, "publish", return_value=("CreatedPR", "https://github.com/example/repo/pull/1")) as publish:
                s.apply(args, ident)
                inspect.assert_called_once_with("checkly", directory, wanted, scope)
                publish.assert_called_once_with(planned)
                self.assertFalse(s.read_json(args.output.read_bytes())["failed"])

    def test_apply_rejects_changed_conflicting_content(self):
        wanted = standards()
        scope = frozenset({".coderabbit.yaml"})
        first = plan({".coderabbit.yaml": b"old"}, wanted, scope)
        changed = plan({".coderabbit.yaml": b"new local edit"}, wanted, scope)
        ident = {"build_id": JOB, "template_commit": PIN, "pipeline_slug": s.SLUG, "schema_version": 1}
        doc = {**ident, "preview_job_id": JOB, "mode": "reconcile",
               "reconcile_paths": sorted(scope), "preview_failed": False, "rows": [first.row]}
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            file = directory / "approved.json"
            file.write_bytes(s.json_bytes(doc))
            args = SimpleNamespace(approved=file, checksum=s.digest(file.read_bytes()), preview_job_id=JOB,
                                   work=directory, commit=PIN, output=directory / "result.json")
            with patch.dict(os.environ, {"BUILDKITE_JOB_ID": JOB}), \
                    patch.object(s, "load_reviewed_standards", return_value=wanted), \
                    patch.object(s, "inspect", return_value=changed), patch.object(s, "publish") as publish:
                s.apply(args, ident)
                publish.assert_not_called()
                self.assertTrue(s.read_json(args.output.read_bytes())["failed"])


class LocalGitTests(unittest.TestCase):
    def test_reconcile_pr_branch_real_git_and_idempotence(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            repo = root / "provider"
            repo.mkdir()
            remote = root / "remote.git"
            def git(*args, cwd=repo):
                return subprocess.check_output(["git", "-C", str(cwd), *args],
                                               stderr=subprocess.STDOUT).decode().strip()
            git("init", "-b", "main")
            git("config", "user.name", "Standards Tests")
            git("config", "user.email", "standards@example.invalid")
            git("config", "commit.gpgsign", "false")
            (repo / ".coderabbit.yaml").write_text("custom: true")
            (repo / "main.tf").write_text("terraform {}")
            (repo / ".platform").mkdir()
            (repo / ".platform/release.json").write_text('{"version":"v0.1.0"}')
            git("add", ".")
            git("commit", "-m", "seed")
            git("init", "--bare", str(remote), cwd=root)
            git("remote", "add", "origin", str(remote))
            git("push", "origin", "main")
            base = git("rev-parse", "HEAD")
            result = s.plan_repository(s.git_snapshot(repo, base), "checkly", base,
                                       standards(), frozenset({".coderabbit.yaml"}))
            result.repo = repo
            real_run = s.run
            url = "https://github.com/GurdipSCode/devops-terraform-services-checkly/pull/1"

            def run(args, purpose, **kwargs):
                if args[0] == "gh":
                    self.assertIn("chore(platform): reconcile repository standards", args)
                    self.assertIn("Explicitly approved conflict replacements: .coderabbit.yaml",
                                  args[args.index("--body") + 1])
                    return (url + "\n").encode()
                return real_run(args, purpose, **kwargs)

            with patch.object(s, "run", side_effect=run):
                self.assertEqual(s.publish(result), ("CreatedPR", url))
            branch = git("for-each-ref", "--format=%(refname)", "refs/heads/platform", cwd=remote)
            head = git("rev-parse", branch, cwd=remote)
            self.assertEqual(git("rev-parse", "refs/heads/main", cwd=remote), base)
            self.assertEqual(git("show", f"{head}:main.tf"), "terraform {}")
            self.assertEqual(git("show", f"{head}:.platform/release.json"), '{"version":"v0.1.0"}')
            self.assertEqual(set(git("diff", "--name-only", base, head).splitlines()), set(result.changes))
            with patch.object(s, "gh_json", return_value=[{"url": url, "headRefOid": head}]):
                self.assertEqual(s.publish(result), ("ExistingPR", url))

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
