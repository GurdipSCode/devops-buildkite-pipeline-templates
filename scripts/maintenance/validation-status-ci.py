#!/usr/bin/env python3
"""Protected-main service and module validation-status reconciliation for the existing sync pipeline.

Only service/module initial YAML and selected GitHub provider settings are changed.
No secret values, API response bodies or raw pipeline configurations are published.
"""
from __future__ import annotations

import argparse
import base64
from copy import deepcopy
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
ORG = "gurdipdevops"
OWNER = "GurdipSCode"
PREFIX = "devops-terraform-services-"
MODULE_PREFIX = "devops-terraform-modules-"
PREFIXES = {"service": PREFIX, "module": MODULE_PREFIX}
MAINTENANCE = "devops-platform-opentofu-pipeline-sync"
CLUSTER = "e121d8c9-e133-4f47-a97a-c13aa3cff90c"
MARKER = "PLATFORM_VALIDATION_STATUS_OWNER"
MARKER_VALUE = "initial-v1"
CONTEXT = "buildkite/opentofu-validation"
CONTEXTS = {"service": CONTEXT, "module": "buildkite/opentofu-module-validation"}
TEMPLATE_FILES = {"service": ("validate.yml", "pipeline.yml", "bootstrap.ps1"),
                  "module": ("pipeline.yml", "module-ci.ps1")}
CONDITION = 'build.branch != "main" || build.pull_request.id != null'
FALLBACK = (
    f'    if: ({CONDITION}) && build.env("{MARKER}") != "{MARKER_VALUE}"\n'
)
NOTIFY = {"github_commit_status": {"context": CONTEXT, "blocked_builds_as_pending": True}, "if": CONDITION}
NOTIFY_TEXT = (
    'notify:\n'
    '  - github_commit_status:\n'
    f'      context: "{CONTEXT}"\n'
    '      blocked_builds_as_pending: true\n'
    f'    if: {CONDITION}\n'
)
DESIRED_SETTINGS = {"build_pull_requests": True, "publish_commit_status": True,
                    "publish_blocked_as_pending": True}
REPORT = "validation-status-preview.json"
SAFE_NAME = re.compile(r"[a-z][a-z0-9-]{0,62}\Z")
HEX = re.compile(r"[0-9a-f]{64}\Z")
COMMIT = re.compile(r"[0-9a-f]{40}\Z")
ALLOWED_LOADERS = {"buildkite-agent pipeline upload",
                   "buildkite-agent pipeline upload .buildkite/pipeline.yml",
                   'buildkite-agent pipeline upload ".buildkite/pipeline.yml"'}


class ControlledError(Exception):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ControlledError(message)


def canonical(value) -> bytes:
    return json.dumps(value, ensure_ascii=True, sort_keys=True, separators=(",", ":")).encode()


def sha(value: bytes | str) -> str:
    return hashlib.sha256(value.encode() if isinstance(value, str) else value).hexdigest()


def normalized(value: str) -> str:
    return value.replace("\r\n", "\n")


def valid_uuid(value) -> bool:
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value.lower()
    except (ValueError, AttributeError):
        return False


def repo_matches(value: str, name: str) -> bool:
    return value in (f"https://github.com/{OWNER}/{name}",
                     f"https://github.com/{OWNER}/{name}.git",
                     f"git@github.com:{OWNER}/{name}.git",
                     f"git@github.com:{OWNER}/{name}")


def parse_select(value: str) -> list[str]:
    names = [name.strip() for name in value.split(",")]
    require(1 <= len(names) <= 50 and all(SAFE_NAME.fullmatch(x) and x != "all" for x in names)
            and len(set(names)) == len(names), "Select 1–50 unique lowercase repository suffixes. Use explicit batches.")
    return sorted(names)


def repository_type(value: str) -> str:
    require(isinstance(value, str) and value in PREFIXES, "Select service or module repositories.")
    return value


def kind_for_name(name: str) -> str:
    for kind, prefix in PREFIXES.items():
        if name.startswith(prefix) and SAFE_NAME.fullmatch(name[len(prefix):]):
            return kind
    raise ControlledError("Unexpected service/module repository name.")


def notification(kind: str) -> dict:
    return {"github_commit_status": {"context": CONTEXTS[repository_type(kind)],
                                    "blocked_builds_as_pending": True}, "if": CONDITION}


def notification_text(kind: str) -> str:
    return NOTIFY_TEXT.replace(CONTEXT, CONTEXTS[repository_type(kind)])


def yaml_config(text: str):
    # Import only for reconciliation; ordinary repository sync needs no PyYAML.
    try:
        import yaml
    except ImportError:
        raise ControlledError("Install the pinned PyYAML dependency on the trusted maintenance agent.") from None
    require(isinstance(text, str) and 0 < len(text) <= 262144 and "\x00" not in text,
            "Unsupported initial YAML size or format.")
    class UniqueLoader(yaml.SafeLoader):
        pass
    def mapping(loader, node, deep=False):
        result = {}
        for k, v in node.value:
            key = loader.construct_object(k, deep=deep)
            if not isinstance(key, str) or key in result:
                raise ControlledError("Unsupported YAML key or duplicate mapping key.")
            result[key] = loader.construct_object(v, deep=deep)
        return result
    UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)
    try:
        # Avoid rewriting YAML with aliases, custom tags, directives or multiple docs.
        require(not any(isinstance(t, (yaml.tokens.AliasToken, yaml.tokens.AnchorToken,
                                       yaml.tokens.TagToken, yaml.tokens.DirectiveToken,
                                       yaml.tokens.DocumentStartToken, yaml.tokens.DocumentEndToken))
                        for t in yaml.scan(text)), "Complex YAML requires manual review.")
        data = yaml.load(text, Loader=UniqueLoader)
        tree = yaml.compose(text, Loader=UniqueLoader)
    except yaml.YAMLError:
        raise ControlledError("Invalid or unsupported initial YAML; no changes made.") from None
    require(isinstance(data, dict) and isinstance(tree, yaml.nodes.MappingNode)
            and not tree.flow_style, "Expected block-style pipeline YAML.")
    return data, tree


def configure_yaml(raw: str, suffix: str, kind: str = "service") -> str:
    """Add only the owner marker and canonical notification; preserve other text."""
    repository_type(kind)
    require(isinstance(raw, str), "Buildkite has no readable initial YAML configuration.")
    text = normalized(raw)
    data, tree = yaml_config(text)
    require(set(data) <= {"env", "agents", "steps", "notify"}, "Custom initial pipeline keys require manual review.")
    env = data.get("env", {})
    require(isinstance(env, dict), "Initial YAML environment must be a mapping.")
    if kind == "service":
        require(env.get("VAULT_NAMESPACE") in (f"DevOps/opentofu-services/{suffix}/dev",
                                              f"DevOps/opentofu-services/{suffix}/prd"),
                "Vault namespace does not match the selected service.")
        require(not env.get("PLATFORM_PIPELINE_MODE"),
                "Fixed deployment-mode override requires manual review.")
    else:
        # Module CI deliberately has no Vault/backend or deployment credentials.
        # Unknown env variables must be reviewed rather than copied into PR builds.
        require(set(env) <= {"TF_IN_AUTOMATION", "TF_INPUT", MARKER},
                "Module pipeline contains unexpected environment variables; review credential-free PR execution.")
    steps = data.get("steps")
    require(isinstance(steps, list) and len(steps) == 1 and isinstance(steps[0], dict),
            "Expected one standard initial pipeline upload step.")
    step = steps[0]
    require(set(step) <= {"label", "key", "command", "agents", "timeout_in_minutes"}
            and isinstance(step.get("command"), str) and step["command"] in ALLOWED_LOADERS,
            "Unrecognised or conditional initial upload step; review manually.")
    marker_exists = MARKER in env
    notify_exists = "notify" in data
    wanted_notify = notification(kind)
    require(not marker_exists or env[MARKER] == MARKER_VALUE, "Existing status owner marker differs; review manually.")
    require(not notify_exists or data["notify"] == [wanted_notify], "Existing initial notification differs; review manually.")
    if marker_exists and notify_exists:
        return raw
    expected = deepcopy(data)
    expected.setdefault("env", {})[MARKER] = MARKER_VALUE
    expected["notify"] = [wanted_notify]
    if not marker_exists:
        lines = text.splitlines(keepends=True)
        if "env" not in data:
            # Standard module uploaders often contain only steps.
            lines.insert(0, f'env:\n  {MARKER}: "{MARKER_VALUE}"\n\n')
        else:
            env_key, env_node = next((k, v) for k, v in tree.value if k.value == "env")
            require(env_key.start_mark.column == 0, "Complex env layout requires manual review.")
            if not env:
                # Accept the ordinary empty flow mapping, preserving its comment.
                index = env_key.start_mark.line
                matched = re.fullmatch(r"env:[ \t]*\{[ \t]*\}[ \t]*(#[^\n]*)?\n?", lines[index])
                require(matched is not None, "Complex empty env layout requires manual review.")
                comment = (" " + matched.group(1)) if matched.group(1) else ""
                lines[index] = f'env:{comment}\n  {MARKER}: "{MARKER_VALUE}"\n'
            else:
                require(not env_node.flow_style and bool(env_node.value), "Complex env layout requires manual review.")
                first = env_node.value[0][0]
                require(first.start_mark.line > env_key.start_mark.line and first.start_mark.column > 0,
                        "Unsupported initial env indentation.")
                lines.insert(first.start_mark.line, " " * first.start_mark.column + f'{MARKER}: "{MARKER_VALUE}"\n')
        text = "".join(lines)
    if not notify_exists:
        text = text.rstrip("\n") + "\n\n" + notification_text(kind)
    verified, _ = yaml_config(text)
    require(verified == expected, "Refusing a YAML change outside the reviewed notification and marker.")
    return text.replace("\n", "\r\n") if "\r\n" in raw else text


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(NoRedirect())


def api(method: str, url: str, headers: dict, operation: str, body=None):
    payload = canonical(body) if body is not None else None
    request = urllib.request.Request(url, data=payload, method=method,
                                     headers={"Accept": "application/json", "User-Agent": "opentofu-status-maintenance",
                                              "Content-Type": "application/json", **headers})
    try:
        with OPENER.open(request, timeout=30) as response:
            raw = response.read(8 * 1024 * 1024 + 1)
        require(len(raw) <= 8 * 1024 * 1024, f"{operation}: response too large.")
        return json.loads(raw) if raw else None
    except urllib.error.HTTPError as exc:
        raise ControlledError(f"{operation}: HTTP {exc.code}.") from None
    except (urllib.error.URLError, TimeoutError, OSError, ValueError):
        raise ControlledError(f"{operation}: transport or response error.") from None


def vault_credentials(access: str, role: str, secret: str) -> tuple[str, str]:
    address = os.environ.get("VAULT_ADDR", "").rstrip("/")
    require(os.environ.get("VAULT_NAMESPACE") == "DevOps", "Expected Vault namespace DevOps.")
    require(address in ("https://vaultdev.gssira.com:8200", "https://vaultdev.gssira.com")
            or (address == "http://vaultdev.gssira.com:8200"
                and os.environ.get("MAINTENANCE_ALLOW_HTTP_LAB") == "true"),
            "Vault origin is not approved for maintenance credentials.")
    if address.startswith("http:"):
        print("WARNING: Vault uses HTTP; isolated development lab only.")
    require(bool(role and secret), "Buildkite did not inject the maintenance AppRole credentials.")
    headers = {"X-Vault-Namespace": "DevOps"}
    token = api("POST", f"{address}/v1/auth/approle/login", headers, "Vault AppRole login",
                {"role_id": role, "secret_id": secret})["auth"]["client_token"]
    require(isinstance(token, str) and bool(token), "Invalid Vault session.")
    headers["X-Vault-Token"] = token
    try:
        creds = []
        for service in ("github", "buildkite"):
            result = api("GET", f"{address}/v1/kv/data/platform/{service}/pipeline-maintenance-{access}",
                         headers, f"Read {service} {access} credential")
            value = result["data"]["data"]["token"]
            require(isinstance(value, str) and bool(value) and not any(c.isspace() for c in value),
                    f"Invalid {service} maintenance token field.")
            creds.append(value)
        return tuple(creds)
    finally:
        try:
            api("POST", f"{address}/v1/auth/token/revoke-self", headers, "Vault session revoke")
        except ControlledError:
            print("WARNING: Vault token revocation could not be confirmed; short TTL is the fallback.")


def run_native(args: list[str], cwd: Path = ROOT, input_text: str | None = None) -> str:
    try:
        result = subprocess.run(args, cwd=cwd, text=True, encoding="utf-8", input=input_text,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False)
    except (OSError, UnicodeError):
        raise ControlledError(f"Unable to run {args[0]}. Check the agent PATH.") from None
    require(result.returncode == 0, f"{args[0]} operation failed (exit {result.returncode}).")
    return result.stdout.strip()


def agent(*args: str, cwd: Path = ROOT) -> str:
    return run_native(["buildkite-agent", *args], cwd)


def metadata(key: str) -> str:
    value = agent("meta-data", "get", key)
    require(bool(value), f"Missing metadata: {key}.")
    return value


def build_context() -> dict:
    expected = {"BUILDKITE": "true", "BUILDKITE_BRANCH": "main",
                "BUILDKITE_PULL_REQUEST": "false", "BUILDKITE_PIPELINE_SLUG": MAINTENANCE,
                "BUILDKITE_ORGANIZATION_SLUG": ORG}
    require(all(os.environ.get(k) == v for k, v in expected.items()),
            "Restricted to protected-main pipeline sync jobs.")
    require(repo_matches(os.environ.get("BUILDKITE_REPO", ""), "devops-buildkite-pipeline-templates"),
            "Unexpected maintenance checkout repository.")
    commit = os.environ.get("BUILDKITE_COMMIT", "")
    build = os.environ.get("BUILDKITE_BUILD_ID", "")
    job = os.environ.get("BUILDKITE_JOB_ID", "")
    require(bool(COMMIT.fullmatch(commit)) and valid_uuid(build) and valid_uuid(job),
            "Invalid Buildkite commit, build or job identity.")
    require(run_native(["git", "rev-parse", "HEAD"]) == commit, "Unexpected checked-out commit.")
    return {"build_id": build, "template_commit": commit, "pipeline_slug": MAINTENANCE}


def drop_secrets() -> tuple[str, str]:
    role = os.environ.pop("VAULT_APPROLE_ROLE_ID", "")
    secret = os.environ.pop("VAULT_APPROLE_SECRET_ID", "")
    for name in ("VAULT_TOKEN", "GH_TOKEN", "GITHUB_TOKEN", "BUILDKITE_API_TOKEN",
                 "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"):
        os.environ.pop(name, None)
    return role, secret


class Fleet:
    def __init__(self, gh: str, bk: str):
        self.gh = {"Authorization": f"Bearer {gh}", "X-GitHub-Api-Version": "2022-11-28"}
        self.bk = {"Authorization": f"Bearer {bk}"}

    def github(self, path: str, operation: str):
        return api("GET", "https://api.github.com/" + path, self.gh, operation)

    def buildkite(self, method: str, name: str, body=None):
        return api(method, f"https://api.buildkite.com/v2/organizations/{ORG}/pipelines/{name}",
                   self.bk, f"Buildkite {method} {name}", body)

    def verify_repository(self, name: str) -> str:
        kind = kind_for_name(name)
        prefix = f"repos/{OWNER}/{name}"
        repo = self.github(prefix, "Read repository identity")
        require(repo.get("full_name") == f"{OWNER}/{name}" and repo.get("default_branch") == "main"
                and repo.get("archived") is False and repo.get("fork") is False,
                "GitHub repository identity, main branch, fork or archive status differs.")
        commit = self.github(prefix + "/git/ref/heads/main", "Resolve repository main")["object"]["sha"]
        require(bool(COMMIT.fullmatch(commit)), "Invalid repository main commit.")
        for file in TEMPLATE_FILES[kind]:
            local = ROOT / "templates" / kind / ".buildkite" / file
            content = self.github(f"{prefix}/contents/.buildkite/{file}?ref={commit}",
                                  f"Verify {kind} {file}")
            require(content.get("type") == "file" and content.get("encoding") == "base64",
                    f"Target {file} is not a readable file.")
            try:
                code = base64.b64decode(content["content"], validate=False).decode("utf-8")
            except (ValueError, UnicodeError, KeyError):
                raise ControlledError(f"Invalid target {file} content.") from None
            require(normalized(code) == normalized(local.read_text(encoding="utf-8")),
                    f"Target {file} differs from reviewed templates: run repository pipeline sync and merge first.")
            if file == TEMPLATE_FILES[kind][0]:
                expected_fallback = notification_text(kind).removesuffix(f"    if: {CONDITION}\n") + FALLBACK
                require(normalized(code).endswith(expected_fallback),
                        "Missing reviewed fallback handoff: sync updated template first.")
        return commit


def plan_pipeline(fleet: Fleet, suffix: str, kind: str = "service") -> tuple[dict, dict, dict]:
    repository_type(kind)
    require(isinstance(suffix, str) and bool(SAFE_NAME.fullmatch(suffix)) and suffix != "all",
            "Invalid repository suffix.")
    name = PREFIXES[kind] + suffix
    commit = fleet.verify_repository(name)
    original = fleet.buildkite("GET", name)
    require(original.get("slug") == name and valid_uuid(original.get("id"))
            and repo_matches(original.get("repository", ""), name)
            and original.get("cluster_id") == CLUSTER
            and original.get("default_branch") == "main" and original.get("archived_at") is None
            and not original.get("pipeline_template_uuid"),
            "Buildkite pipeline identity, repository, cluster, main branch, or template differs.")
    provider = original.get("provider", {})
    settings = provider.get("settings", {})
    require(provider.get("id") == "github" and settings.get("repository") == f"{OWNER}/{name}"
            and settings.get("trigger_mode", "code") == "code",
            "Not the expected GitHub code-triggered pipeline.")
    require(settings.get("build_pull_request_forks") is False,
            "Fork PR settings are not verified disabled; review isolated PR execution manually.")
    require(settings.get("prevent_custom_statuses_from_using_buildkite_prefix", False) is False,
            "Organisation/pipeline prohibits the selected custom status prefix; review manually.")
    config = original.get("configuration")
    desired = configure_yaml(config, suffix, kind)
    patch = {}
    if config != desired:
        patch["configuration"] = desired
    changes = {k: v for k, v in DESIRED_SETTINGS.items() if settings.get(k) is not v}
    if changes:
        patch["provider_settings"] = changes
    # Do not alter live configuration while builds are scheduled or running.
    if patch:
        require(original.get("scheduled_builds_count") == 0 and original.get("running_builds_count") == 0,
                "Pipeline has active builds or activity cannot be confirmed; wait and retry.")
    # Only publish hashes of the exact configuration and provider settings.
    # Never place actual YAML, env, webhook URLs or API values in the artifact.
    identity = {k: original.get(k) for k in ("id", "slug", "repository", "cluster_id", "default_branch",
                                             "archived_at", "branch_configuration", "pipeline_template_uuid")}
    row = {"repository_type": kind, "provider": suffix, "repository": f"{OWNER}/{name}", "pipeline": name,
           "repository_main": commit, "pipeline_id": original["id"],
           "before_sha256": sha(canonical({"identity": identity, "configuration": config, "settings": settings})),
           "patch_sha256": sha(canonical(patch)),
           "changes": (["Initial YAML: status owner + notification"] if config != desired else [])
                      + [f"GitHub setting: {k} = true" for k in sorted(changes)],
           "status": "WouldUpdate" if patch else "Current"}
    return row, patch, original


def verify_applied(before: dict, after: dict, patch: dict) -> None:
    for key in ("id", "slug", "repository", "cluster_id", "default_branch", "archived_at",
                "branch_configuration", "pipeline_template_uuid"):
        require(after.get(key) == before.get(key), "Pipeline identity or branch settings changed; stop and inspect.")
    expected = patch.get("configuration", before["configuration"])
    require(yaml_config(normalized(after["configuration"]))[0] == yaml_config(normalized(expected))[0],
            "API readback YAML differs from approved configuration.")
    old_settings = before["provider"]["settings"]
    new_settings = after["provider"]["settings"]
    intended = {**old_settings, **patch.get("provider_settings", {})}
    require(all(new_settings.get(k) == v for k, v in intended.items()),
            "GitHub provider settings readback differs; review manually.")


def publish(work: Path, name: str, data: dict) -> str:
    path = work / name
    path.write_bytes(canonical(data) + b"\n")
    agent("artifact", "upload", name, cwd=work)
    return sha(path.read_bytes())


def preview(fleet: Fleet, context: dict, work: Path) -> None:
    require(metadata("status-safety-review") == "confirmed", "PR isolation and maintenance review not confirmed.")
    kind = repository_type(metadata("status-repository-type"))
    names = parse_select(metadata("status-providers"))
    print(f"Repository type: {kind}; validation status: {CONTEXTS[kind]}")
    rows = []
    for name in names:
        try:
            row, _, _ = plan_pipeline(fleet, name, kind)
        except ControlledError as exc:
            row = {"repository_type": kind, "provider": name, "status": "Blocked", "reason": str(exc)}
        rows.append(row)
        print(f"{name}: {row['status']} " + row.get("reason", ""))
        for change in row.get("changes", []):
            print(f"  - {change}")
    report = {**context, "schema_version": 2, "repository_type": kind, "preview_job_id": os.environ["BUILDKITE_JOB_ID"], "rows": rows}
    checksum = publish(work, REPORT, report)
    require(not any(row["status"] == "Blocked" for row in rows),
            "At least one repository is blocked. No changes or approval step uploaded.")
    if not any(row["status"] == "WouldUpdate" for row in rows):
        print("[OK] All selected pipelines already compliant.")
        return
    agent("meta-data", "set", "status-preview-job", report["preview_job_id"])
    print("Review the preview artifact. Approval SHA-256:", checksum)
    agent("pipeline", "upload", str(ROOT / ".buildkite/maintenance/validation-status-approved.yml"))


def approved_preview(context: dict, work: Path) -> list[dict]:
    checksum = metadata("status-approved-checksum")
    job = metadata("status-preview-job")
    require(bool(HEX.fullmatch(checksum)) and valid_uuid(job), "Invalid preview approval identity or checksum.")
    agent("artifact", "download", "--step", job, "--build", context["build_id"],
          "--include-retried-jobs", REPORT, ".", cwd=work)
    path = work / REPORT
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 1024 * 1024,
            "Missing or invalid approved preview artifact.")
    raw = path.read_bytes()
    require(sha(raw) == checksum, "Approved preview checksum differs.")
    report = json.loads(raw)
    require(report.get("schema_version") == 2 and report.get("preview_job_id") == job
            and all(report.get(k) == v for k, v in context.items()), "Preview is not from this build and commit.")
    kind = repository_type(report.get("repository_type"))
    require(kind == metadata("status-repository-type"), "Repository type differs from the approved preview.")
    rows = report["rows"]
    require(isinstance(rows, list) and 1 <= len(rows) <= 50
            and all(isinstance(row, dict) and row.get("status") in ("Current", "WouldUpdate")
                    and row.get("repository_type") == kind
                    and isinstance(row.get("provider"), str) and SAFE_NAME.fullmatch(row["provider"])
                    and row["provider"] != "all"
                    and row.get("pipeline") == PREFIXES[kind] + row["provider"]
                    for row in rows)
            and len(set(row["provider"] for row in rows)) == len(rows),
            "Invalid approved target set.")
    require(any(row["status"] == "WouldUpdate" for row in rows), "Nothing approved for update.")
    return rows


def apply(fleet: Fleet, approved: list[dict], context: dict, work: Path) -> None:
    require(bool(approved) and len({row["repository_type"] for row in approved}) == 1,
            "Use a single repository type per approved batch.")
    # Every target must still match the approved read-only preview before the
    # first mutation. Re-read again immediately before each PATCH.
    for row in approved:
        require(plan_pipeline(fleet, row["provider"], row["repository_type"])[0] == row,
                f"{row['provider']}: settings or repository changed since approval; start a new build.")
    results = []
    try:
        for row in approved:
            if row["status"] == "Current":
                results.append({"repository_type": row["repository_type"], "provider": row["provider"], "status": "Current"})
                continue
            current, patch, before = plan_pipeline(fleet, row["provider"], row["repository_type"])
            require(current == row, f"{row['provider']}: settings changed while applying; stop.")
            # An interrupted PATCH may already have succeeded. Record attempts
            # and never retry automatically or roll back unknown concurrent edits.
            item = {"repository_type": row["repository_type"], "provider": row["provider"], "status": "PatchAttempted"}
            results.append(item)
            fleet.buildkite("PATCH", row["pipeline"], patch)
            after = fleet.buildkite("GET", row["pipeline"])
            verify_applied(before, after, patch)
            item["status"] = "Updated"
            print(f"[OK] {row['provider']}: initial status configuration verified by API readback.")
    finally:
        publish(work, "validation-status-apply.json", {**context, "rows": results})
    print("[OK] Test real PR builds before changing required GitHub or Mergify checks.")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("phase", choices=["dispatch", "preview", "apply"])
    args = parser.parse_args()
    role, secret = drop_secrets()
    try:
        context = build_context()
        if args.phase == "dispatch":
            option = metadata("sync-operation")
            routes = {"repositories": "sync-repositories.yml", "validation-status": "validation-status.yml"}
            require(option in routes, "Invalid maintenance operation.")
            agent("pipeline", "upload", str(ROOT / ".buildkite/maintenance" / routes[option]))
            return 0
        with tempfile.TemporaryDirectory(prefix="validation-status-") as temp:
            work = Path(temp)
            # No write credential is read until checksum and identity are verified.
            approved = approved_preview(context, work) if args.phase == "apply" else None
            if args.phase == "preview":
                require(metadata("status-safety-review") == "confirmed",
                        "PR safety review not confirmed.")
            gh, bk = vault_credentials("write" if args.phase == "apply" else "read", role, secret)
            role = secret = ""
            fleet = Fleet(gh, bk)
            gh = bk = ""
            if args.phase == "preview":
                preview(fleet, context, work)
            else:
                apply(fleet, approved, context, work)
        return 0
    except ControlledError as exc:
        print(f"Validation-status maintenance stopped: {exc}", file=sys.stderr)
    except Exception:
        # Avoid printing response bodies, arbitrary pipeline text or secret values.
        print("Validation-status maintenance stopped: unexpected response or local error; review prerequisites.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
