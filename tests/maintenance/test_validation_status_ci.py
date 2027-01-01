"""Offline regression tests; no Vault, Buildkite or GitHub calls."""
import copy
import base64
import json
import tempfile
import importlib.util
import pathlib
import sys
import unittest
from unittest.mock import patch

PATH = pathlib.Path(__file__).resolve().parents[2] / "scripts/maintenance/validation-status-ci.py"
SPEC = importlib.util.spec_from_file_location("validation_status_ci", PATH)
m = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = m
SPEC.loader.exec_module(m)

BASE = """# Preserve this comment.
env:
  VAULT_ADDR: 'http://vaultdev.gssira.com:8200'
  VAULT_NAMESPACE: 'DevOps/opentofu-services/axiom/prd'
  VAULT_ROLE_ID_SECRET_KEY: 'role-ref'
  VAULT_SECRET_ID_SECRET_KEY: 'secret-ref'
steps:
  - label: ':pipeline: Upload deployment pipeline'
    key: upload-pipeline
    command: "buildkite-agent pipeline upload .buildkite/pipeline.yml"
    agents:
      queue: OpenTofu
"""


MODULE_BASE = """# Credential-free module CI.
steps:
  - label: ':pipeline: Upload module pipeline'
    command: "buildkite-agent pipeline upload .buildkite/pipeline.yml"
    agents:
      queue: OpenTofu
"""


def old_record(kind="service"):
    name = m.PREFIXES[kind] + "axiom"
    return {
        "id": "e121d8c9-e133-4f47-a97a-c13aa3cff90c", "slug": name,
        "repository": f"https://github.com/{m.OWNER}/{name}.git",
        "cluster_id": m.CLUSTER, "default_branch": "main",
        "archived_at": None, "branch_configuration": "main",
        "pipeline_template_uuid": None, "configuration": BASE if kind == "service" else MODULE_BASE,
        "scheduled_builds_count": 0, "running_builds_count": 0,
        "provider": {"id": "github", "settings": {"repository": f"{m.OWNER}/{name}",
                    "trigger_mode": "code", "build_pull_request_forks": False,
                    "build_pull_requests": False, "publish_commit_status": False,
                    "publish_blocked_as_pending": True, "build_tags": False}},
    }


class FakeFleet:
    def __init__(self, record=None):
        self.record = record if record is not None else old_record()
        self.calls = []
        self.commit = "a" * 40

    def verify_repository(self, name):
        return self.commit

    def buildkite(self, method, name, body=None):
        self.calls.append((method, name, copy.deepcopy(body)))
        if method == "PATCH":
            self.record["configuration"] = body.get("configuration", self.record["configuration"])
            self.record["provider"]["settings"].update(body.get("provider_settings", {}))
        return copy.deepcopy(self.record)


class StatusCI(unittest.TestCase):
    def test_yaml_preserves_existing_steps_and_values(self):
        before, _ = m.yaml_config(BASE)
        wanted = m.configure_yaml(BASE, "axiom")
        after, _ = m.yaml_config(wanted)
        self.assertIn("# Preserve this comment.", wanted)
        self.assertEqual(after["steps"], before["steps"])
        self.assertEqual(after["notify"], [m.NOTIFY])
        self.assertEqual(after["env"].pop(m.MARKER), m.MARKER_VALUE)
        self.assertEqual(after, {**before, "notify": [m.NOTIFY]})

    def test_already_current_is_byte_identical(self):
        wanted = m.configure_yaml(BASE.replace("\n", "\r\n"), "axiom")
        self.assertIn("\r\n", wanted)
        self.assertEqual(m.configure_yaml(wanted, "axiom"), wanted)

    def test_refuses_wrong_namespace_and_complex_yaml(self):
        for value in (
            BASE.replace("axiom/prd", "github/prd"),
            BASE.replace("env:", "env: &env"),
            BASE.replace("env:", "env:\n  VAULT_ADDR: duplicate"),
            BASE + "notify:\n  - email: someone@example.com\n",
            BASE.replace("upload-pipeline", "upload-pipeline\n    soft_fail: true"),
            BASE.replace("queue: OpenTofu", "queue: OpenTofu\n  - command: echo extra"),
        ):
            with self.subTest(value=value), self.assertRaises(m.ControlledError):
                m.configure_yaml(value, "axiom")

    def test_refuses_wrong_marker(self):
        value = BASE.replace("env:", 'env:\n  PLATFORM_VALIDATION_STATUS_OWNER: different')
        with self.assertRaises(m.ControlledError):
            m.configure_yaml(value, "axiom")

    def test_plan_only_intended_fields_and_no_raw_config_in_report(self):
        fleet = FakeFleet()
        row, changes, before = m.plan_pipeline(fleet, "axiom")
        self.assertEqual(row["status"], "WouldUpdate")
        self.assertEqual(set(changes), {"configuration", "provider_settings"})
        self.assertEqual(changes["provider_settings"],
                         {"build_pull_requests": True, "publish_commit_status": True})
        report = m.canonical(row)
        for unwanted in (b"secret-ref", b"role-ref", b"VAULT_ADDR", b"vaultdev"):
            self.assertNotIn(unwanted, report)
        self.assertTrue(all(c[0] != "PATCH" for c in fleet.calls))

    def test_plan_refuses_wrong_identity_active_build_or_forks(self):
        for key, value in (("slug", "wrong"), ("running_builds_count", 1), ("cluster_id", "other"),
                           ("repository", "https://github.com/other/repo"), ("pipeline_template_uuid", "template")):
            with self.subTest(key=key):
                record = old_record()
                record[key] = value
                with self.assertRaises(m.ControlledError):
                    m.plan_pipeline(FakeFleet(record), "axiom")
        record = old_record()
        record["provider"]["settings"]["build_pull_request_forks"] = True
        with self.assertRaises(m.ControlledError):
            m.plan_pipeline(FakeFleet(record), "axiom")

    def test_apply_readback_idempotency_and_preservation(self):
        fleet = FakeFleet()
        row, _, _ = m.plan_pipeline(fleet, "axiom")
        with patch.object(m, "publish"):
            m.apply(fleet, [row], {}, pathlib.Path("."))
        self.assertEqual(m.plan_pipeline(fleet, "axiom")[0]["status"], "Current")
        self.assertEqual(fleet.record["branch_configuration"], "main")
        self.assertFalse(fleet.record["provider"]["settings"]["build_tags"])
        self.assertEqual(sum(c[0] == "PATCH" for c in fleet.calls), 1)

    def test_apply_changed_repository_refuses_before_patch(self):
        fleet = FakeFleet()
        row, _, _ = m.plan_pipeline(fleet, "axiom")
        fleet.commit = "b" * 40
        with patch.object(m, "publish"), self.assertRaises(m.ControlledError):
            m.apply(fleet, [row], {}, pathlib.Path("."))
        self.assertFalse(any(c[0] == "PATCH" for c in fleet.calls))

    def test_apply_changed_settings_refuses_before_patch(self):
        fleet = FakeFleet()
        row, _, _ = m.plan_pipeline(fleet, "axiom")
        fleet.record["provider"]["settings"]["build_tags"] = True
        with patch.object(m, "publish"), self.assertRaises(m.ControlledError):
            m.apply(fleet, [row], {}, pathlib.Path("."))
        self.assertFalse(any(c[0] == "PATCH" for c in fleet.calls))

    def test_approved_names_are_bounded(self):
        self.assertEqual(m.parse_select("github, axiom"), ["axiom", "github"])
        for value in ("all", "axiom,axiom", "../axiom", "Axiom"):
            with self.assertRaises(m.ControlledError):
                m.parse_select(value)

    def test_module_without_env_creates_only_marker_and_module_notify(self):
        before, _ = m.yaml_config(MODULE_BASE)
        wanted = m.configure_yaml(MODULE_BASE, "axiom", "module")
        after, _ = m.yaml_config(wanted)
        self.assertEqual(after["steps"], before["steps"])
        self.assertEqual(after["env"], {m.MARKER: m.MARKER_VALUE})
        self.assertEqual(after["notify"], [m.notification("module")])
        self.assertNotIn("VAULT_", wanted)
        self.assertNotIn(m.CONTEXT, wanted)
        self.assertEqual(m.configure_yaml(wanted, "axiom", "module"), wanted)

    def test_module_empty_env_and_existing_benign_env(self):
        for prefix in ("env: {} # keep this\n", 'env:\n  TF_INPUT: "false"\n'):
            with self.subTest(prefix=prefix):
                old = prefix + MODULE_BASE
                before, _ = m.yaml_config(old)
                after, _ = m.yaml_config(m.configure_yaml(old, "axiom", "module"))
                self.assertEqual(after["env"], {**before["env"], m.MARKER: m.MARKER_VALUE})

    def test_module_refuses_vault_env_and_cross_type_notification(self):
        for config in (BASE, MODULE_BASE + "\n" + m.NOTIFY_TEXT,
                       "env:\n  GITHUB_TOKEN: secret\n" + MODULE_BASE):
            with self.subTest(config=config), self.assertRaises(m.ControlledError):
                m.configure_yaml(config, "axiom", "module")
        with self.assertRaises(m.ControlledError):
            m.configure_yaml(MODULE_BASE, "axiom", "service")

    def test_module_plan_apply_and_rejection_of_wrong_identity(self):
        fleet = FakeFleet(old_record("module"))
        row, _, _ = m.plan_pipeline(fleet, "axiom", "module")
        self.assertEqual(row["repository_type"], "module")
        self.assertEqual(row["pipeline"], m.MODULE_PREFIX + "axiom")
        with patch.object(m, "publish"):
            m.apply(fleet, [row], {}, pathlib.Path("."))
        self.assertEqual(m.plan_pipeline(fleet, "axiom", "module")[0]["status"], "Current")
        self.assertEqual(m.yaml_config(fleet.record["configuration"])[0]["notify"], [m.notification("module")])
        self.assertTrue(all(call[1] == m.MODULE_PREFIX + "axiom" for call in fleet.calls))
        with self.assertRaises(m.ControlledError):
            m.plan_pipeline(fleet, "axiom", "service")

    def test_mixed_approved_batch_rejected(self):
        service = FakeFleet(old_record())
        module = FakeFleet(old_record("module"))
        rows = [m.plan_pipeline(service, "axiom")[0], m.plan_pipeline(module, "axiom", "module")[0]]
        with self.assertRaises(m.ControlledError):
            m.apply(service, rows, {}, pathlib.Path("."))
        self.assertFalse(any(c[0] == "PATCH" for c in service.calls))

    def test_module_repository_checks_only_module_files(self):
        fleet = m.Fleet("mock", "mock")
        name = m.MODULE_PREFIX + "axiom"
        requests = []
        def response(path, operation):
            requests.append(path)
            if "/contents/" in path:
                file = path.split("/contents/.buildkite/")[1].split("?")[0]
                content = (m.ROOT / "templates/module/.buildkite" / file).read_bytes()
                return {"type": "file", "encoding": "base64", "content": base64.b64encode(content).decode()}
            if path.endswith("/git/ref/heads/main"):
                return {"object": {"sha": "a" * 40}}
            return {"full_name": f"{m.OWNER}/{name}", "default_branch": "main", "archived": False, "fork": False}
        with patch.object(fleet, "github", side_effect=response):
            self.assertEqual(fleet.verify_repository(name), "a" * 40)
        self.assertTrue(any("/contents/.buildkite/module-ci.ps1" in p for p in requests))
        self.assertFalse(any("validate.yml" in p or "bootstrap.ps1" in p for p in requests))

    def test_module_approval_binds_type_and_pipeline_name(self):
        row = m.plan_pipeline(FakeFleet(old_record("module")), "axiom", "module")[0]
        job = "e121d8c9-e133-4f47-a97a-c13aa3cff90c"
        ctx = {"build_id": job, "template_commit": "a" * 40, "pipeline_slug": m.MAINTENANCE}
        with tempfile.TemporaryDirectory() as temp:
            work = pathlib.Path(temp)
            for kind, pipeline, valid in (("module", row["pipeline"], True),
                                         ("service", row["pipeline"], False),
                                         ("module", m.PREFIX + "axiom", False)):
                report = {**ctx, "schema_version": 2, "repository_type": "module",
                          "preview_job_id": job, "rows": [{**row, "pipeline": pipeline}]}
                raw = m.canonical(report)
                (work / m.REPORT).write_bytes(raw)
                values = {"status-approved-checksum": m.sha(raw), "status-preview-job": job,
                          "status-repository-type": kind}
                with patch.object(m, "metadata", side_effect=values.__getitem__), patch.object(m, "agent"):
                    if valid:
                        self.assertEqual(m.approved_preview(ctx, work), [row])
                    else:
                        with self.assertRaises(m.ControlledError):
                            m.approved_preview(ctx, work)

    def test_templates_handoff_exact(self):
        root = PATH.parents[2]
        fallback = root / "templates/service/.buildkite/validate.yml"
        self.assertTrue(fallback.read_text().endswith(m.FALLBACK))
        module = root / "templates/module/.buildkite/pipeline.yml"
        self.assertTrue(module.read_text().endswith(m.FALLBACK))
        self.assertIn(f'context: "{m.CONTEXTS["module"]}"', module.read_text())
        onboarding = root.parent / "devops-platform-onboarding-service/scripts/buildkite/pipeline.ps1"
        if onboarding.exists():
            text = onboarding.read_text()
            self.assertIn(f'{m.MARKER}: "{m.MARKER_VALUE}"', text)
            self.assertIn(m.NOTIFY_TEXT.strip(), text)


if __name__ == "__main__":
    unittest.main()
