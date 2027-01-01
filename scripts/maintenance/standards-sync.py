#!/usr/bin/env python3
"""Read-only standards planning and approval-bound GitHub PR creation.

Only the Python standard library, git and gh are required. The trusted PowerShell
entry point supplies the existing maintenance credentials via process environment.
Provider repositories are never checked out or executed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

OWNER = "GurdipSCode"
PREFIX = "devops-terraform-services-"
MODULE_PREFIX = "devops-terraform-modules-"

def repository_prefix(repository_type: str) -> str:
    if repository_type == "service":
        return PREFIX
    if repository_type == "module":
        return MODULE_PREFIX
    raise SyncError("Invalid repository type.")
CENTRAL = f"{OWNER}/devops-buildkite-pipeline-templates"
CENTRAL_URL = f"https://github.com/{CENTRAL}.git"
SLUG = "devops-platform-opentofu-standards-sync"
MANIFEST = ".platform/standards.json"
TEMPLATE_DIR = "templates/service/governance"
CONFIG = "config/repository-standards.json"
OVERRIDES = "config/repository-standards-overrides.json"
MODULE_OVERRIDES = "config/repository-standards-module-overrides.json"
MODULE_TEMPLATE_DIR = "templates/module/governance"
VALIDATION_CONTEXT = {
    "service": "buildkite/opentofu-validation",
    "module": "buildkite/opentofu-module-validation",
}
VALIDATION_FILE = {
    "service": ".buildkite/validate.yml",
    "module": ".buildkite/pipeline.yml",
}
MODULE_SPECIFIC = {".coderabbit.yaml", ".github/pull_request_template.md",
                   "README-repository-governance.md", "docs/architecture.md",
                   "docs/operations.md", "docs/recovery.md"}
MAX_BLOB = 1024 * 1024
PROVIDER = re.compile(r"[a-z][a-z0-9-]{0,62}\Z")
COMMIT = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})\Z")
HASH = re.compile(r"[0-9a-f]{64}\Z")
UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\Z")
# A hard allowlist, independent of the central JSON: never sync .tf, pipelines,
# runtime state, secrets, arbitrary scripts, workflow files, or Git internals.
ALLOWED = {
    ".coderabbit.yaml": "managed", ".gitguardian.yaml": "managed",
    ".mergify.yml": "render", ".gitignore": "merge",
    ".editorconfig": "managed", ".prettierrc.yaml": "managed",
    ".prettierignore": "managed", "lefthook.yml": "managed",
    "renovate.json": "managed", "cliff.toml": "managed",
    "scripts/hooks/validate-commit-message.ps1": "managed",
    ".github/CODEOWNERS": "seed-only",
    ".github/pull_request_template.md": "seed-only",
    "docs/architecture.md": "seed-only", "docs/operations.md": "seed-only",
    "docs/recovery.md": "seed-only", "docs/adr/0000-template.md": "seed-only",
    "README-repository-governance.md": "seed-only",
}
RECONCILABLE = frozenset(path for path, mode in ALLOWED.items() if mode in {"managed", "render", "merge"})
ALTERNATIVES = {
    ".github/CODEOWNERS": ["CODEOWNERS", "docs/CODEOWNERS"],
    ".github/pull_request_template.md": ["pull_request_template.md", "docs/pull_request_template.md"],
    ".coderabbit.yaml": [".coderabbit.yml"],
    ".gitguardian.yaml": [".gitguardian.yml"],
    ".mergify.yml": [".mergify.yaml", ".github/mergify.yml", ".github/mergify.yaml"],
    "lefthook.yml": ["lefthook.yaml", ".lefthook.yml", ".lefthook.yaml"],
    "renovate.json": ["renovate.jsonc", "renovate.json5", ".github/renovate.json",
                      ".github/renovate.jsonc", ".github/renovate.json5",
                      ".renovaterc", ".renovaterc.json", ".renovaterc.jsonc",
                      ".renovaterc.json5", ".whitesource"],
    ".prettierrc.yaml": [".prettierrc", ".prettierrc.yml", ".prettierrc.json",
                         ".prettierrc.js", ".prettierrc.cjs", ".prettierrc.mjs",
                         "prettier.config.js", "prettier.config.cjs"],
}
BEGIN = b"# BEGIN PLATFORM REPOSITORY STANDARDS"
END = b"# END PLATFORM REPOSITORY STANDARDS"
PLACEHOLDER = "REPLACE_WITH_BUILDKITE_PR_VALIDATION_CHECK"


class SyncError(Exception):
    """A safe, operator-facing diagnostic; never include raw external stderr."""


class ReconcileRequired(SyncError):
    """A content conflict which explicit scoped reconciliation may resolve."""


def validate_scope(mode: str, paths: object) -> frozenset[str]:
    if mode not in {"audit", "sync", "reconcile"} or not isinstance(paths, list):
        raise SyncError("Invalid reconciliation scope.")
    if any(not isinstance(p, str) or p not in RECONCILABLE for p in paths):
        raise SyncError("Reconciliation may target only explicitly managed governance paths.")
    if paths != sorted(set(paths)):
        raise SyncError("Reconciliation scope must be unique and sorted.")
    if (mode == "reconcile") != bool(paths):
        raise SyncError("A reconcile operation requires a nonempty scope; audit/sync cannot replace conflicts.")
    return frozenset(paths)


def select_reconcile_paths(mode: str, value: str) -> frozenset[str]:
    if mode != "reconcile":
        if value != "none":
            raise SyncError("Reconciliation scope is not allowed in audit or sync mode.")
        return validate_scope(mode, [])
    if value == "all":
        paths = sorted(RECONCILABLE)
    else:
        parts = [x.strip() for x in value.split(",")]
        if len(set(parts)) != len(parts):
            raise SyncError("Duplicate reconciliation path.")
        paths = sorted(parts)
    return validate_scope(mode, paths)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def normal(data: bytes) -> bytes:
    # Validate text; preserve all whitespace except CRLF/LF equivalence.
    if b"\x00" in data or len(data) > MAX_BLOB:
        raise SyncError("Non-text or oversized standards file.")
    try:
        data.decode("utf-8", errors="strict")
    except UnicodeError as exc:
        raise SyncError("Standards file is not UTF-8 text.") from exc
    return data.replace(b"\r\n", b"\n")


def text_digest(data: bytes) -> str:
    return digest(normal(data))


def json_bytes(data: object) -> bytes:
    return (json.dumps(data, ensure_ascii=True, indent=2, sort_keys=True) + "\n").encode()


def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise SyncError("Duplicate JSON property.")
        result[key] = value
    return result


def read_json(data: bytes):
    try:
        return json.loads(data.decode("utf-8-sig"), object_pairs_hook=no_duplicates)
    except (ValueError, UnicodeError) as exc:
        raise SyncError("Invalid JSON document.") from exc


def run(args: list[str], purpose: str, *, cwd: Path | None = None,
        data: bytes | None = None, timeout: int = 180) -> bytes:
    try:
        result = subprocess.run(args, cwd=cwd, input=data, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise SyncError(f"{purpose} could not be completed.") from exc
    if result.returncode:
        raise SyncError(f"{purpose} failed (exit {result.returncode}).")
    return result.stdout


def git(repo: Path, args: list[str], purpose: str, data: bytes | None = None) -> bytes:
    return run(["git", "-C", str(repo), *args], purpose, data=data)


def gh_json(args: list[str], purpose: str):
    return read_json(run(["gh", *args], purpose))


@dataclass(frozen=True)
class Blob:
    mode: str
    data: bytes


class Snapshot:
    """A tree reader which refuses case collisions, symlinks and path obstructions."""
    def __init__(self, entries: dict[str, tuple[str, str]],
                 read: Callable[[str], bytes]):
        self.entries = entries
        self.read = read

    def get(self, path: str) -> Blob | None:
        wanted = path.casefold()
        parts = wanted.split("/")
        prefix_set = {"/".join(parts[:i]) for i in range(1, len(parts))}
        # Reject case-folded conflicts at every ancestor, even if the leaf
        # has a different name (e.g. .GITHUB/ versus .github/ on Windows).
        expected_ancestors = {"/".join(path.split("/")[:i]) for i in range(1, len(parts))}
        for name in self.entries:
            folded = name.casefold()
            if folded == wanted and name != path:
                raise SyncError("Case-insensitive managed-path collision.")
            if folded in prefix_set or folded.startswith(wanted + "/"):
                raise SyncError("Managed path is obstructed by a file or directory.")
            name_parts = name.split("/")
            for i in range(1, min(len(parts), len(name_parts))):
                parent = "/".join(name_parts[:i])
                if parent.casefold() in prefix_set and parent not in expected_ancestors:
                    raise SyncError("Case-insensitive managed-directory collision.")
        entry = self.entries.get(path)
        if entry is None:
            return None
        mode, object_id = entry
        if mode not in {"100644", "100755"}:
            raise SyncError("Managed path is not a regular Git file.")
        data = self.read(object_id)
        normal(data)
        return Blob(mode, data)


def git_snapshot(repo: Path, commit: str) -> Snapshot:
    if not COMMIT.fullmatch(commit):
        raise SyncError("Invalid Git revision.")
    output = git(repo, ["ls-tree", "-r", "-z", "--full-tree", commit], "Inspect repository tree")
    entries = {}
    for raw in output.split(b"\x00"):
        if not raw:
            continue
        metadata, name = raw.split(b"\t", 1)
        mode, _kind, oid = metadata.decode("ascii").split()
        entries[os.fsdecode(name)] = (mode, oid)

    def read(oid: str) -> bytes:
        size = int(git(repo, ["cat-file", "-s", oid], "Inspect standards file size"))
        if size > MAX_BLOB:
            raise SyncError("Standards file exceeds 1 MiB.")
        return git(repo, ["cat-file", "blob", oid], "Read standards file")
    return Snapshot(entries, read)


def required(snapshot: Snapshot, path: str) -> bytes:
    blob = snapshot.get(path)
    if blob is None:
        raise SyncError(f"Central template missing: {path}")
    return blob.data


def valid_provider(value: object) -> bool:
    return isinstance(value, str) and PROVIDER.fullmatch(value) is not None


def check_names(value) -> list[str]:
    if not isinstance(value, list) or not 1 <= len(value) <= 10:
        raise SyncError("Buildkite validation check list is missing or invalid.")
    if any(not isinstance(x, str) or not x or len(x) > 250 or x != x.strip()
           or not x.isprintable() or PLACEHOLDER in x or "REPLACE_WITH_" in x for x in value):
        raise SyncError("Invalid Buildkite validation check name.")
    if len(set(value)) != len(value):
        raise SyncError("Duplicate Buildkite validation check name.")
    return value


@dataclass
class Standards:
    commit: str
    files: dict[str, bytes]
    overrides: dict[str, dict]
    repository_type: str = "service"
    default_checks: tuple[str, ...] = ()
    validation_template: bytes | None = None


def parse_validation_config(config: object, repository_type: str) -> tuple[tuple[str, ...], dict[str, dict]]:
    repository_prefix(repository_type)
    if not isinstance(config, dict) or type(config.get("schema_version")) is not int:
        raise SyncError("Invalid standards overrides.")
    version = config["schema_version"]
    fields = {"schema_version", "providers"}
    if version == 2:
        fields.add("defaults")
    elif version != 1:
        raise SyncError("Unsupported standards overrides schema version.")
    if set(config) != fields or not isinstance(config.get("providers"), dict):
        raise SyncError("Invalid standards overrides fields.")
    overrides = config["providers"]
    for name, settings in overrides.items():
        if not valid_provider(name) or not isinstance(settings, dict) or set(settings) != {"buildkite_validation_checks"}:
            raise SyncError("Unknown provider override configuration.")
        check_names(settings["buildkite_validation_checks"])
    if version == 1:
        return (), overrides
    defaults = config["defaults"]
    if not isinstance(defaults, dict) or set(defaults) != {"buildkite_validation_checks"}:
        raise SyncError("Invalid default validation configuration.")
    checks = tuple(check_names(defaults["buildkite_validation_checks"]))
    # Default only to the exact context published by the shared family template.
    # Additional or custom checks belong in expressly reviewed repo overrides.
    if checks != (VALIDATION_CONTEXT[repository_type],):
        raise SyncError("Default validation check must match the repository-family template context.")
    return checks, overrides


def load_standards(snapshot: Snapshot, commit: str, repository_type: str = "service") -> Standards:
    repository_prefix(repository_type)
    spec = read_json(required(snapshot, CONFIG))
    if not isinstance(spec, dict) or spec.get("schema_version") != 1 or not isinstance(spec.get("files"), list):
        raise SyncError("Invalid central standards manifest.")
    modes = {}
    for entry in spec["files"]:
        if not isinstance(entry, dict) or set(entry) != {"path", "mode"}:
            raise SyncError("Invalid managed-file entry.")
        path, mode = entry["path"], entry["mode"]
        if not isinstance(path, str) or path in modes or ALLOWED.get(path) != mode:
            raise SyncError("Unknown, duplicate or unsafe managed-file entry.")
        modes[path] = mode
    if modes != ALLOWED:
        raise SyncError("Central inventory differs from the engine allowlist.")
    config = read_json(required(snapshot, MODULE_OVERRIDES if repository_type == "module" else OVERRIDES))
    default_checks, overrides = parse_validation_config(config, repository_type)
    validation_template = None
    if default_checks:
        validation_template = normal(required(snapshot, f"templates/{repository_type}/{VALIDATION_FILE[repository_type]}"))
        expected_notification = (
            'notify:\n'
            '  - github_commit_status:\n'
            f'      context: "{VALIDATION_CONTEXT[repository_type]}"\n'
            '      blocked_builds_as_pending: true\n'
            '    if: (build.branch != "main" || build.pull_request.id != null) '
            '&& build.env("PLATFORM_VALIDATION_STATUS_OWNER") != "initial-v1"\n'
        ).encode()
        # Deliberately require the reviewed, canonical notification block;
        # fail closed if a template edit removes or changes its semantics.
        if not validation_template.endswith(expected_notification):
            raise SyncError("Central validation pipeline does not publish the expected default status.")
    files = {p: normal(required(snapshot,
            f"{MODULE_TEMPLATE_DIR if repository_type == 'module' and p in MODULE_SPECIFIC else TEMPLATE_DIR}/{p}"))
             for p in modes}
    if files[".mergify.yml"].count(PLACEHOLDER.encode()) != 3:
        # One explanatory comment, two actual check conditions.
        raise SyncError("Unexpected Mergify template placeholder count.")
    return Standards(commit, files, overrides, repository_type, default_checks, validation_template)


def render_mergify(template: bytes, checks: list[str]) -> bytes:
    check_names(checks)
    # Replace two whole YAML scalar lines with JSON-quoted YAML scalars.
    # The names are treated as data, not as YAML syntax or regex.
    output = []
    replacements = 0
    for line in normal(template).decode().splitlines(keepends=True):
        if line.strip() == f"- check-success = {PLACEHOLDER}":
            indent = line[:len(line) - len(line.lstrip())]
            output.extend(indent + "- " + json.dumps(f"check-success = {name}", ensure_ascii=True) + "\n"
                          for name in checks)
            replacements += 1
        elif PLACEHOLDER in line:
            if not line.lstrip().startswith("#"):
                raise SyncError("Unexpected Mergify placeholder.")
            # Remove template-only instructions from the rendered output.
            continue
        else:
            output.append(line)
    if replacements != 2:
        raise SyncError("Mergify must require validation both before queue and merge.")
    result = "".join(output).encode()
    if PLACEHOLDER.encode() in result:
        raise SyncError("Unresolved Mergify validation check.")
    return result


def desired_block(template: bytes) -> bytes:
    body = normal(template).rstrip(b"\n")
    if BEGIN in body or END in body:
        raise SyncError("Nested ignore managed-block marker.")
    return BEGIN + b"\n" + body + b"\n" + END + b"\n"


def locate_block(data: bytes) -> tuple[int, int] | None:
    starts, ends = [], []
    position = 0
    for line in data.splitlines(keepends=True):
        plain = line.rstrip(b"\r\n")
        if (BEGIN in plain or END in plain) and plain not in {BEGIN, END}:
            raise SyncError("Malformed managed .gitignore marker.")
        if plain == BEGIN:
            starts.append(position)
        if plain == END:
            ends.append(position + len(line))
        position += len(line)
    if not starts and not ends:
        return None
    if len(starts) != 1 or len(ends) != 1 or starts[0] >= ends[0]:
        raise SyncError("Malformed or duplicate managed .gitignore section.")
    return starts[0], ends[0]


def merge_ignore(existing: bytes | None, template: bytes, previous: str | None, *, reconcile: bool = False) -> tuple[bytes, str]:
    block = desired_block(template)
    tracked = text_digest(block)
    if existing is None:
        if previous is not None and not reconcile:
            raise ReconcileRequired("Previously managed .gitignore was removed.")
        return block, tracked
    normal(existing)
    region = locate_block(existing)
    if region is None:
        if previous is not None and not reconcile:
            raise ReconcileRequired("Previously managed .gitignore section was removed.")
        # Local entries last, including deliberate negations, remain intact.
        if normal(existing).rstrip(b"\n") == normal(template).rstrip(b"\n"):
            return block, tracked
        return block + b"\n" + existing, tracked
    start, end = region
    old_block = existing[start:end]
    old_hash = text_digest(old_block)
    if old_hash == tracked:
        return existing, tracked
    if (previous is None or old_hash != previous) and not reconcile:
        raise ReconcileRequired("Managed .gitignore section has local changes.")
    return existing[:start] + block + existing[end:], tracked


def load_record(snapshot: Snapshot, provider: str, repository_type: str = "service") -> tuple[Blob | None, str, dict]:
    old = snapshot.get(MANIFEST)
    if old is None:
        return None, "", {}
    record = read_json(old.data)
    if (not isinstance(record, dict) or record.get("schema_version") != 1
            or record.get("repository_type", "service") != repository_type
            or record.get("provider") != provider or record.get("standards_repository") != CENTRAL
            or not isinstance(record.get("standards_commit"), str)
            or not COMMIT.fullmatch(record["standards_commit"])
            or not isinstance(record.get("managed_files"), dict)):
        raise SyncError("Invalid or foreign .platform/standards.json.")
    managed = record["managed_files"]
    for path, item in managed.items():
        if (ALLOWED.get(path) not in {"managed", "render", "merge"}
                or not isinstance(item, dict) or set(item) != {"mode", "sha256"}
                or item.get("mode") != ALLOWED[path] or not isinstance(item.get("sha256"), str)
                or not HASH.fullmatch(item["sha256"])):
            raise SyncError("Invalid tracked standards hash.")
    return old, record["standards_commit"], managed


@dataclass
class Planned:
    row: dict
    changes: dict[str, Blob]
    repo: Path | None = None


def plan_repository(snapshot: Snapshot, provider: str, base: str, standards: Standards,
                    reconcile_paths: frozenset[str] = frozenset()) -> Planned:
    repository_type = standards.repository_type
    if not reconcile_paths <= RECONCILABLE:
        raise SyncError("Invalid reconciliation path.")
    row = {"provider": provider, "repository": f"{OWNER}/{repository_prefix(repository_type)}{provider}",
           "base_commit": base, "current_standards_commit": "", "target_commit": standards.commit,
           "status": "", "files": [], "conflicts": [], "deferred": [], "preserved": []}
    changes: dict[str, Blob] = {}

    def conflict(path, reason):
        row["conflicts"].append({"path": path, "reason": str(reason)})

    def add(path, old: Blob | None, content: bytes, action: str, reason: str | None = None):
        desired = Blob(old.mode if old else "100644", content)
        if old and old == desired:
            return
        changes[path] = desired
        row["files"].append({
            "path": path, "action": action, "before_sha256": digest(old.data) if old else None,
            "after_sha256": digest(content), "before_mode": old.mode if old else None,
            "after_mode": desired.mode,
        })
        if reason:
            row["files"][-1]["reconcile_reason"] = reason

    try:
        old_record, pin, prior = load_record(snapshot, provider, repository_type)
    except SyncError as exc:
        conflict(MANIFEST, exc)
        row["status"] = "Conflict"
        return Planned(row, {})
    row["current_standards_commit"] = pin
    managed = dict(prior)
    for path, mode in ALLOWED.items():
        try:
            old = snapshot.get(path)
            previous = prior.get(path, {}).get("sha256")
            alternatives = [alt for alt in ALTERNATIVES.get(path, []) if snapshot.get(alt) is not None]
            if path == ".github/pull_request_template.md":
                for prefix in (".github/pull_request_template/", "docs/pull_request_template/", "pull_request_template/"):
                    if any(name.casefold().startswith(prefix) for name in snapshot.entries):
                        alternatives.append(prefix)
            if alternatives:
                if previous:
                    raise SyncError("Alternative configuration appeared beside a managed file.")
                row["deferred"].append({"path": path, "reason": "Alternative configuration already exists: " + ", ".join(alternatives)})
                continue
            checks = None
            if mode == "render":
                if provider in standards.overrides:
                    # Explicit lists replace, rather than silently supplement, the default.
                    checks = standards.overrides[provider]["buildkite_validation_checks"]
                elif standards.default_checks:
                    # Do not deploy the status requirement before pipeline sync has
                    # installed the matching validation template on target main.
                    validation_path = VALIDATION_FILE[repository_type]
                    installed = snapshot.get(validation_path)
                    if (installed is None or standards.validation_template is None
                            or normal(installed.data) != standards.validation_template):
                        row["deferred"].append({"path": path, "reason":
                            f"Default validation status deferred: sync and merge the matching {validation_path} first."})
                        continue
                    checks = list(standards.default_checks)
                else:
                    row["deferred"].append({"path": path, "reason": "Configure exact Buildkite PR validation check names centrally."})
                    continue
            desired = standards.files[path]
            if mode == "seed-only":
                if old is None:
                    add(path, old, desired, "Seed")
                else:
                    row["preserved"].append(path)
                continue
            if mode == "render":
                desired = render_mergify(desired, checks)
            if mode == "merge":
                try:
                    merged, hashed = merge_ignore(old.data if old else None, desired, previous)
                    add(path, old, merged, "MergeSection")
                except ReconcileRequired as exc:
                    if path not in reconcile_paths:
                        raise
                    merged, hashed = merge_ignore(old.data if old else None, desired, previous, reconcile=True)
                    add(path, old, merged, "ReconcileMergeSection", str(exc))
            else:
                hashed = text_digest(desired)
                if old is None:
                    if previous is not None:
                        reason = "Previously managed file was removed."
                        if path not in reconcile_paths:
                            raise ReconcileRequired(reason)
                        add(path, old, desired, "ReconcileRestore", reason)
                    else:
                        add(path, old, desired, "Create")
                elif text_digest(old.data) != hashed:
                    reason = None
                    if previous is None:
                        reason = "Existing customised file has not been adopted."
                    elif text_digest(old.data) != previous:
                        reason = "Managed file has local changes."
                    if reason:
                        if path not in reconcile_paths:
                            raise ReconcileRequired(reason + " Select this path in an approved reconcile operation or review manually.")
                        add(path, old, desired, "ReconcileReplace", reason)
                    else:
                        add(path, old, desired, "Update")
                # Equality means safe first adoption without rewriting line endings.
            managed[path] = {"mode": mode, "sha256": hashed}
        except SyncError as exc:
            conflict(path, exc)

    if row["conflicts"]:
        # Never publish a partial set of related governance files.
        row["files"] = []
        row["status"] = "Conflict"
        return Planned(row, {})
    if changes or managed != prior or old_record is None:
        record = {"schema_version": 1, "provider": provider, "standards_repository": CENTRAL,
                  "standards_commit": standards.commit, "managed_files": managed}
        if repository_type == "module":
            record["repository_type"] = "module"
        add(MANIFEST, old_record, json_bytes(record), "RecordStandards")
    row["files"].sort(key=lambda x: x["path"])
    row["status"] = "WouldCreatePR" if changes else ("Deferred" if row["deferred"] else "Current")
    return Planned(row, changes)


def clone(url: str, into: Path) -> tuple[Path, str]:
    run(["git", "clone", "--quiet", "--no-checkout", "--single-branch", "--branch", "main",
         "--", url, str(into)], "Clone reviewed repository", timeout=300)
    base = git(into, ["rev-parse", "refs/remotes/origin/main"], "Resolve repository main").decode().strip()
    if not COMMIT.fullmatch(base):
        raise SyncError("Cannot resolve repository main commit.")
    return into, base


def load_reviewed_standards(work: Path, commit: str, repository_type: str = "service") -> Standards:
    repo, _ = clone(CENTRAL_URL, work / "central")
    git(repo, ["merge-base", "--is-ancestor", commit, "refs/remotes/origin/main"],
        "Verify reviewed standards commit is on main")
    return load_standards(git_snapshot(repo, commit), commit, repository_type)


def select_providers(value: str) -> list[str] | None:
    if value == "all":
        return None
    parts = [x.strip() for x in value.split(",")]
    if not 1 <= len(parts) <= 100 or any(not valid_provider(x) for x in parts):
        raise SyncError("Use lowercase provider names, comma-separated names, or all.")
    return sorted(set(parts))


def discover(names: list[str] | None, repository_type: str = "service") -> list[str]:
    prefix = repository_prefix(repository_type)
    if names is not None:
        return names
    rows = gh_json(["repo", "list", OWNER, "--limit", "1000", "--json", "name,nameWithOwner"],
                   "Discover provider repositories")
    if not isinstance(rows, list) or len(rows) >= 1000:
        raise SyncError("Repository discovery reached the limit; select explicit providers.")
    names = []
    for row in rows:
        name = row.get("name", "")
        if row.get("nameWithOwner", "").casefold() != f"{OWNER}/{name}".casefold():
            raise SyncError("Repository ownership mismatch.")
        if name.startswith(prefix) and valid_provider(name[len(prefix):]):
            names.append(name[len(prefix):])
    if not names:
        raise SyncError("No matching accessible provider repositories.")
    return sorted(set(names))


def inspect(provider: str, work: Path, standards: Standards,
            reconcile_paths: frozenset[str] = frozenset()) -> Planned:
    if not valid_provider(provider):
        raise SyncError("Invalid provider identifier.")
    repository_type = standards.repository_type
    repo_name = f"{OWNER}/{repository_prefix(repository_type)}{provider}"
    info = gh_json(["repo", "view", repo_name, "--json", "nameWithOwner,defaultBranchRef,isArchived,isFork"],
                   "Inspect provider repository")
    if (not isinstance(info, dict) or str(info.get("nameWithOwner", "")).casefold() != repo_name.casefold()
            or type(info.get("isArchived")) is not bool or type(info.get("isFork")) is not bool):
        raise SyncError("Cannot verify provider repository ownership or status.")
    def skipped(status, reason):
        return Planned({"provider": provider, "repository": repo_name, "base_commit": "",
                        "current_standards_commit": "", "target_commit": standards.commit,
                        "status": status, "files": [], "conflicts": [], "deferred": [],
                        "preserved": [], "message": reason}, {})
    if info["isArchived"] or info["isFork"]:
        return skipped("Skipped", "Archived repository or fork.")
    if not info.get("defaultBranchRef"):
        return skipped("EmptyRepository", "Seed an approved main branch before synchronising.")
    if info["defaultBranchRef"].get("name") != "main":
        return skipped("Skipped", "Default branch is not main; review manually.")
    repo, base = clone(f"https://github.com/{repo_name}.git", work / ("provider-" + provider))
    plan = plan_repository(git_snapshot(repo, base), provider, base, standards, reconcile_paths)
    plan.repo = repo
    return plan


def error_row(provider: str, commit: str, reason: str, repository_type: str = "service") -> dict:
    return {"provider": provider, "repository": f"{OWNER}/{repository_prefix(repository_type)}{provider}",
            "base_commit": "", "current_standards_commit": "", "target_commit": commit,
            "status": "Failed", "files": [], "conflicts": [], "deferred": [],
            "preserved": [], "message": reason}


def identity(commit: str) -> dict:
    env = os.environ
    if (env.get("BUILDKITE") != "true" or env.get("BUILDKITE_BRANCH") != "main"
            or env.get("BUILDKITE_PULL_REQUEST") != "false" or env.get("BUILDKITE_PIPELINE_SLUG") != SLUG
            or env.get("BUILDKITE_COMMIT") != commit or not COMMIT.fullmatch(commit)
            or not UUID.fullmatch(env.get("BUILDKITE_BUILD_ID", ""))
            or not UUID.fullmatch(env.get("BUILDKITE_JOB_ID", ""))):
        raise SyncError("Only the registered protected-main Buildkite pipeline is authorised.")
    return {"schema_version": 1, "pipeline_slug": SLUG, "template_commit": commit,
            "build_id": env["BUILDKITE_BUILD_ID"]}


def emit(path: Path, report: dict) -> None:
    path.write_bytes(json_bytes(report))


def preview(args, ident: dict) -> None:
    repository_type = getattr(args, "repository_type", "service")
    report = {**ident, "repository_type": repository_type, "preview_job_id": os.environ["BUILDKITE_JOB_ID"],
              "mode": args.mode, "reconcile_paths": [], "preview_failed": False, "diagnostic": "", "rows": []}
    try:
        scope = select_reconcile_paths(args.mode, args.reconcile_paths)
        report["reconcile_paths"] = sorted(scope)
        standards = load_reviewed_standards(args.work, args.commit, repository_type)
        for provider in discover(select_providers(args.providers), repository_type):
            try:
                report["rows"].append(inspect(provider, args.work, standards, scope).row)
            except SyncError as exc:
                report["rows"].append(error_row(provider, args.commit, str(exc), repository_type))
                report["preview_failed"] = True
            except Exception:
                report["rows"].append(error_row(provider, args.commit, "Unexpected repository planning error.", repository_type))
                report["preview_failed"] = True
    except SyncError as exc:
        report["preview_failed"] = True
        report["diagnostic"] = str(exc)
    except Exception:
        report["preview_failed"] = True
        report["diagnostic"] = "Unexpected standards preview failure."
    emit(args.output, report)


def verify_main(repo: Path, base: str) -> None:
    refs = git(repo, ["ls-remote", "--refs", "origin", "refs/heads/main"], "Revalidate provider main")
    if refs.strip() != (base + "\trefs/heads/main").encode():
        raise SyncError("Provider main changed; start a new preview.")


def create_tree(repo: Path, base: str, changes: dict[str, Blob]) -> str:
    # A temporary clone's index only. No checked out files or repository hooks.
    git(repo, ["read-tree", base], "Load approved base tree")
    for path, blob in sorted(changes.items()):
        if path not in ALLOWED and path != MANIFEST:
            raise SyncError("Unexpected path in approved changes.")
        oid = git(repo, ["hash-object", "-w", "--stdin"], "Create approved file blob", data=blob.data).decode().strip()
        if not COMMIT.fullmatch(oid) or blob.mode not in {"100644", "100755"}:
            raise SyncError("Invalid file blob or mode.")
        git(repo, ["update-index", "--add", "--cacheinfo", f"{blob.mode},{oid},{path}"], "Stage approved file")
    tree = git(repo, ["write-tree"], "Create approved repository tree").decode().strip()
    if not COMMIT.fullmatch(tree):
        raise SyncError("Invalid generated Git tree.")
    # Independent staged diff allowlist check; never delete a tracked file.
    diff = git(repo, ["diff", "--cached", "--name-status", "-z", "--no-renames", base], "Verify staged paths")
    entries = diff.rstrip(b"\x00").split(b"\x00")
    if len(entries) % 2 or any(entries[i] not in {b"A", b"M"} for i in range(0, len(entries), 2)):
        raise SyncError("Unexpected staged operation.")
    if {os.fsdecode(entries[i]) for i in range(1, len(entries), 2)} != set(changes):
        raise SyncError("Staged paths differ from approved changes.")
    return tree


def publish(plan: Planned) -> tuple[str, str]:
    row, repo = plan.row, plan.repo
    if repo is None or not plan.changes:
        raise SyncError("No approved repository change to publish.")
    base = row["base_commit"]
    verify_main(repo, base)
    tree = create_tree(repo, base, plan.changes)
    # Deterministic per reviewed base+result, allowing a repeated preview to
    # recognise an existing PR without replacing an unrelated branch.
    branch = f"platform/standards-{base[:12]}-{tree[:12]}"
    ref = "refs/heads/" + branch
    reconciled = [f["path"] for f in row["files"] if f["action"].startswith("Reconcile")]
    title = ("chore(platform): reconcile repository standards" if reconciled
             else "chore(platform): synchronise repository standards")
    repo_name = row["repository"]
    remote = git(repo, ["ls-remote", "--refs", "origin", ref], "Check rollout branch")
    if remote.strip():
        parts = remote.strip().decode().split("\t")
        if len(parts) != 2 or not COMMIT.fullmatch(parts[0]) or parts[1] != ref:
            raise SyncError("Unexpected existing rollout branch.")
        git(repo, ["fetch", "--no-tags", "origin", ref], "Verify existing rollout branch")
        head = git(repo, ["rev-parse", "FETCH_HEAD"], "Resolve existing rollout branch").decode().strip()
        value = git(repo, ["show", "-s", "--format=%T%n%P", head], "Verify rollout branch tree").decode().splitlines()
        if head != parts[0] or value != [tree, base]:
            raise SyncError("Existing rollout branch differs from approved tree; review manually.")
        prs = gh_json(["pr", "list", "--repo", repo_name, "--head", branch, "--base", "main",
                       "--state", "open", "--json", "url,headRefOid"], "Find existing rollout PR")
        if len(prs) != 1 or prs[0].get("headRefOid") != head:
            raise SyncError("Approved rollout branch exists without a matching open PR; review manually.")
        url = prs[0].get("url", "")
        status = "ExistingPR"
    else:
        commit = git(repo, ["commit-tree", tree, "-p", base, "-m", title], "Create approved standards commit").decode().strip()
        if not COMMIT.fullmatch(commit):
            raise SyncError("Invalid generated commit.")
        verify_main(repo, base)
        # Empty expected ref is a create-only lease; never overwrite any branch.
        git(repo, ["push", f"--force-with-lease={ref}:", "origin", f"{commit}:{ref}"], "Create rollout branch")
        reconcile_note = ("Explicitly approved conflict replacements: " + ", ".join(reconciled) + ".\n\n"
                          if reconciled else "")
        body = ("Update centrally owned repository standards only.\n\n" + reconcile_note +
                f"Approved standards source: {row['target_commit']}\n"
                f"Approved base: {base}\n\n"
                "Review the full diff and Buildkite PR validation. No infrastructure deployment, "
                "deployment pin change, state access or automatic merge was performed.\n")
        try:
            url = run(["gh", "pr", "create", "--repo", repo_name, "--base", "main", "--head", branch,
                       "--title", title, "--body", body], "Create standards upgrade PR").decode().strip()
        except SyncError as exc:
            raise SyncError("Rollout branch was created but PR creation failed; review the branch manually.") from exc
        status = "CreatedPR"
    if not isinstance(url, str) or not re.fullmatch(r"https://github\.com/" + re.escape(repo_name) + r"/pull/[0-9]+", url, re.IGNORECASE):
        raise SyncError("PR publication could not be confirmed; inspect GitHub.")
    return status, url


def approved_rows(path: Path, checksum: str, preview_job_id: str, ident: dict, repository_type: str = "service") -> tuple[list[dict], frozenset[str], str]:
    repository_prefix(repository_type)
    raw = path.read_bytes()
    if not HASH.fullmatch(checksum) or digest(raw) != checksum:
        raise SyncError("The approved preview checksum does not match.")
    report = read_json(raw)
    if (not isinstance(report, dict) or any(report.get(k) != v for k, v in ident.items())
            or report.get("repository_type", "service") != repository_type
            or report.get("preview_job_id") != preview_job_id or not UUID.fullmatch(preview_job_id)
            or report.get("mode") not in {"sync", "reconcile"} or report.get("preview_failed") is not False
            or not isinstance(report.get("rows"), list)):
        raise SyncError("Approval does not match this successful preview and build.")
    scope = validate_scope(report["mode"], report.get("reconcile_paths"))
    names = set()
    eligible = []
    for row in report["rows"]:
        if not isinstance(row, dict) or not valid_provider(row.get("provider")):
            raise SyncError("Invalid approved provider.")
        provider = row["provider"]
        if provider in names or row.get("repository") != f"{OWNER}/{repository_prefix(repository_type)}{provider}":
            raise SyncError("Duplicate or foreign approved provider.")
        names.add(provider)
        if row.get("status") == "WouldCreatePR":
            if not isinstance(row.get("base_commit"), str) or not COMMIT.fullmatch(row["base_commit"]):
                raise SyncError("Invalid approved base commit.")
            if not isinstance(row.get("files"), list):
                raise SyncError("Invalid approved file list.")
            for change in row["files"]:
                if (not isinstance(change, dict) or not isinstance(change.get("action"), str)
                        or not isinstance(change.get("path"), str)):
                    raise SyncError("Invalid approved file change.")
                if change["action"].startswith("Reconcile") and change["path"] not in scope:
                    raise SyncError("Conflict replacement is outside the approved reconciliation scope.")
            eligible.append(row)
    if not eligible:
        raise SyncError("No eligible approved provider.")
    return eligible, scope, report["mode"]


def apply(args, ident: dict) -> None:
    repository_type = getattr(args, "repository_type", "service")
    report = {**ident, "repository_type": repository_type, "apply_job_id": os.environ["BUILDKITE_JOB_ID"], "failed": False,
              "diagnostic": "", "rows": []}
    try:
        expected, scope, mode = approved_rows(args.approved, args.checksum, args.preview_job_id, ident, repository_type)
        report["mode"] = mode
        report["reconcile_paths"] = sorted(scope)
        standards = load_reviewed_standards(args.work, args.commit, repository_type)
        plans = []
        # Validate every approved repository and exact content digest before writing any.
        for row in expected:
            plan = inspect(row["provider"], args.work, standards, scope)
            if plan.row != row:
                raise SyncError("Provider state, planned file hashes or readiness changed after approval. Start a new build.")
            plans.append(plan)
        for plan in plans:
            if plan.repo is None:
                raise SyncError("Approved provider checkout missing.")
            verify_main(plan.repo, plan.row["base_commit"])
        for plan in plans:
            try:
                status, url = publish(plan)
                report["rows"].append({"provider": plan.row["provider"], "status": status, "pull_request": url})
            except SyncError as exc:
                report["failed"] = True
                report["rows"].append({"provider": plan.row["provider"], "status": "Failed", "message": str(exc)})
                # Stop publishing further PRs; existing ones are not rolled back.
                break
            except Exception:
                report["failed"] = True
                report["rows"].append({"provider": plan.row["provider"], "status": "Failed", "message": "Unexpected publication failure; inspect GitHub."})
                break
    except SyncError as exc:
        report["failed"] = True
        report["diagnostic"] = str(exc)
    except Exception:
        report["failed"] = True
        report["diagnostic"] = "Unexpected standards apply failure; inspect GitHub."
    emit(args.output, report)


def main() -> int:
    if sys.version_info < (3, 10):
        print("Python 3.10 or later is required.", file=sys.stderr)
        return 1
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repository-type", choices=["service", "module"], default="service")
    parser.add_argument("--commit", required=True)
    parser.add_argument("--work", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    subs = parser.add_subparsers(dest="phase", required=True)
    p = subs.add_parser("preview")
    p.add_argument("--mode", choices=["audit", "sync", "reconcile"], required=True)
    p.add_argument("--providers", required=True)
    p.add_argument("--reconcile-paths", default="none")
    a = subs.add_parser("apply")
    a.add_argument("--approved", type=Path, required=True)
    a.add_argument("--checksum", required=True)
    a.add_argument("--preview-job-id", required=True)
    args = parser.parse_args()
    try:
        ident = identity(args.commit)
        if args.phase == "preview":
            preview(args, ident)
        else:
            apply(args, ident)
        return 0  # The wrapper uploads reports before enforcing their status.
    except Exception:
        print("Standards operation failed before report generation. Check build context and agent prerequisites.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
