#!/usr/bin/env python3
"""Check that the unified Plugins/ Cargo workspace stays coherent and 100% safe.

Invariants enforced:
- Plugins/Cargo.toml defines [workspace] with [workspace.lints.rust]
  `unsafe_code = "forbid"`, [profile.plugin-dev] and [profile.release] with
  `panic = "abort"`, and Plugins/Cargo.lock is committed at the workspace root.
- Required SDK workspace members exist under Plugins/sdk/:
  flash-plugin, flash-plugin-macros, probe.
- Zero legacy worker / runner / probe-dylib directories or workspace members exist.
- Every member crate inherits `[lints] workspace = true` (forbidding `unsafe`),
  commits no redundant Cargo.lock or per-crate [profile.*], and never declares
  `cdylib`.
- Zero `unsafe` syntax exists in any Rust source under Plugins/.
- Every official plugin manifest declaring `"binary"` has a standalone `[[bin]]`
  crate in workspace.members whose binary name matches `"binary"` and defines
  `src/main.rs` using `#[flash_plugin::main]` (or `flash_plugin::run`).
- No manifest declares retired `"worker"`, `"dylib"`, `"exec"`, or `"install"`.
- Any direct registry dependency declared by multiple member crates agrees on one
  version requirement (preferably inherited via `workspace = true`).

Standard library only; runs under `python3 -I`.
"""

import json
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path

try:
    import tomllib
except ModuleNotFoundError:
    sys.exit("python3 has no tomllib (3.11+): use 'mise run test:plugins'")

DEPENDENCY_TABLES = ("dependencies", "dev-dependencies", "build-dependencies")
REQUIRED_SDK_MEMBERS = (
    "sdk/flash-plugin",
    "sdk/flash-plugin-macros",
    "sdk/probe",
)
RETIRED_DIRS = (
    "worker-sandboxed",
    "worker-host",
    "sdk/flash-plugin-runner",
    "sdk/probe-dylib",
)
RETIRED_MANIFEST_FIELDS = ("worker", "dylib", "exec", "install")
MAIN_MARKER = re.compile(r"#\[\s*(?:flash_plugin::)?main\b|flash_plugin::run(?:_sync)?\s*\(")
UNSAFE_CODE_RE = re.compile(
    r"(?m)^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?unsafe\s+(?:fn|trait|impl|extern)\b"
    r"|\bunsafe\s*\{"
    r"|#\[\s*unsafe\s*\("
    r"|#!\[\s*allow\s*\([^)]*unsafe_code"
)


class CrateError(Exception):
    """A manifest or lock that cannot be read."""


@dataclass(frozen=True)
class Crate:
    directory: str
    root: str
    manifest: dict

    @property
    def name(self):
        return self.manifest.get("package", {}).get("name", "")


@dataclass(frozen=True)
class Declaration:
    crate: Crate
    table: str
    key: str
    spec: dict

    @property
    def package(self):
        return self.spec.get("package", self.key)

    @property
    def registry(self):
        return (
            "path" not in self.spec
            and "git" not in self.spec
            and not self.spec.get("workspace", False)
        )

    @property
    def where(self):
        table = "" if self.table == "dependencies" else f" [{self.table}]"
        return f"{self.crate.directory}{table}"


def read_toml(path):
    try:
        return tomllib.loads(path.read_text())
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as error:
        raise CrateError(f"{path}: {error}") from error


def load_workspace(project):
    ws_path = project / "Plugins/Cargo.toml"
    ws_manifest = read_toml(ws_path)
    members = ws_manifest.get("workspace", {}).get("members", [])
    crates = []
    for member in members:
        directory = f"Plugins/{member}"
        crates.append(Crate(directory, "Plugins", read_toml(project / directory / "Cargo.toml")))
    return ws_manifest, members, crates


def declarations(crate):
    tables = [(name, crate.manifest.get(name, {})) for name in DEPENDENCY_TABLES]
    for target, body in crate.manifest.get("target", {}).items():
        tables += [(f"target.{target}.{name}", body.get(name, {})) for name in DEPENDENCY_TABLES]
    for table, entries in tables:
        for key, spec in entries.items():
            spec = {"version": spec} if isinstance(spec, str) else spec
            yield Declaration(crate, table, key, spec)


def crate_binary_names(crate_manifest):
    bins = [entry.get("name") for entry in crate_manifest.get("bin", []) if entry.get("name")]
    if bins:
        return bins
    pkg = crate_manifest.get("package", {}).get("name", "")
    return [pkg] if pkg else []


def workspace_problems(project, ws_manifest, members, crates):
    problems = []
    if not members:
        problems.append("Plugins/Cargo.toml must declare non-empty [workspace] members")
    rust_lints = ws_manifest.get("workspace", {}).get("lints", {}).get("rust", {})
    if rust_lints.get("unsafe_code") != "forbid":
        problems.append(
            'Plugins/Cargo.toml must set [workspace.lints.rust] unsafe_code = "forbid"'
        )
    profiles = ws_manifest.get("profile", {})
    for required in ("plugin-dev", "release"):
        if required not in profiles:
            problems.append(f"Plugins/Cargo.toml is missing [profile.{required}]")
        elif profiles[required].get("panic") != "abort":
            problems.append(f'Plugins/Cargo.toml [profile.{required}] must set panic = "abort"')
    if not (project / "Plugins/Cargo.lock").is_file():
        problems.append("Plugins/Cargo.lock is missing")

    member_set = set(members)
    for sdk_member in REQUIRED_SDK_MEMBERS:
        if sdk_member not in member_set:
            problems.append(
                f"Plugins/Cargo.toml workspace.members is missing required SDK crate {sdk_member}"
            )
        if not (project / "Plugins" / sdk_member / "Cargo.toml").is_file():
            problems.append(f"required SDK crate Plugins/{sdk_member}/Cargo.toml is missing")

    for retired in RETIRED_DIRS:
        if retired in member_set or (project / "Plugins" / retired).exists():
            problems.append(f"retired legacy path Plugins/{retired} must not exist")

    for path in sorted((project / "Plugins").glob("*/Cargo.toml")):
        name = path.parent.name
        if name not in member_set:
            problems.append(
                f"Plugins/{name}/Cargo.toml is not listed in Plugins/Cargo.toml workspace.members"
            )
    for path in sorted((project / "Plugins/sdk").glob("*/Cargo.toml")):
        rel = f"sdk/{path.parent.name}"
        if rel not in member_set:
            problems.append(
                f"Plugins/{rel}/Cargo.toml is not listed in Plugins/Cargo.toml workspace.members"
            )

    for crate in crates:
        if "profile" in crate.manifest:
            problems.append(
                f"{crate.directory}/Cargo.toml must not define [profile.*]; profiles belong in Plugins/Cargo.toml"
            )
        if not crate.manifest.get("lints", {}).get("workspace", False):
            problems.append(
                f"{crate.directory}/Cargo.toml must set [lints] workspace = true (enforcing forbid(unsafe_code))"
            )
        crate_types = crate.manifest.get("lib", {}).get("crate-type", [])
        if "cdylib" in crate_types:
            problems.append(
                f'{crate.directory}/Cargo.toml must not build a "cdylib"; plugins are standalone binaries'
            )
        if (project / crate.directory / "Cargo.lock").exists():
            problems.append(
                f"{crate.directory}/Cargo.lock is redundant; the workspace shares Plugins/Cargo.lock"
            )
        crate_dir = project / crate.directory
        for rs_file in sorted(crate_dir.rglob("*.rs")):
            text = rs_file.read_text(errors="replace")
            if UNSAFE_CODE_RE.search(text):
                rel = rs_file.relative_to(project)
                problems.append(f"{rel} contains forbidden unsafe code")

    for manifest_path in sorted((project / "Plugins").glob("*/manifest.json")):
        plugin_id = manifest_path.parent.name
        try:
            data = json.loads(manifest_path.read_text())
        except (OSError, json.JSONDecodeError) as error:
            raise CrateError(f"{manifest_path}: {error}") from error
        retired_found = [f for f in RETIRED_MANIFEST_FIELDS if f in data]
        if retired_found:
            for field in retired_found:
                problems.append(
                    f'Plugins/{plugin_id}/manifest.json declares retired "{field}" field; use "binary"'
                )
            continue
        binary = data.get("binary")
        if binary is None:
            continue
        if plugin_id not in member_set:
            problems.append(
                f"Plugins/{plugin_id} declares binary={binary!r} but is not in Plugins/Cargo.toml workspace.members"
            )
        crate_toml = manifest_path.parent / "Cargo.toml"
        if not crate_toml.is_file():
            problems.append(f"Plugins/{plugin_id} declares binary={binary!r} but has no Cargo.toml")
            continue
        crate_manifest = read_toml(crate_toml)
        bins = crate_binary_names(crate_manifest)
        if binary not in bins:
            problems.append(
                f"Plugins/{plugin_id}/manifest.json binary={binary!r} does not match crate [[bin]] targets {bins!r}"
            )
        main_rs = manifest_path.parent / "src/main.rs"
        if not main_rs.is_file():
            problems.append(
                f"Plugins/{plugin_id} declares binary={binary!r} but has no src/main.rs"
            )
        else:
            src_text = main_rs.read_text(errors="replace")
            if not MAIN_MARKER.search(src_text):
                problems.append(
                    f"Plugins/{plugin_id}/src/main.rs must define entrypoint via #[flash_plugin::main]"
                )

    problems += namespace_ledger_problems(project)
    return problems


RESERVED_STATUS_NAMESPACES = frozenset({"source", "history", "otel", "widget", "plugins", "plugin"})
RESERVED_QUERY_SIGILS = frozenset({"!", "@", ":", "/"})
SERVICE_INTERFACE_RE = re.compile(r"^[a-z][a-z0-9_.-]*\.v[0-9]+$")
PRESET_KEY_RE = re.compile(r"^[a-z0-9_-]+$")
FLASH_TOPICS = frozenset({
    "mouse", "hints", "mode", "app", "tab", "pane", "scroll", "history", "url",
    "window", "input", "cursor", "move", "key", "menu",
    "alert", "help", "mappings", "plugins", "logs", "metrics", "notify",
    "commands", "monitors", "telemetry", "about", "resident", "config",
    "updates", "clipboard", "status", "system", "dictate", "cli",
    "events", "screen",
})
RESERVED_BUILTIN_AND_EX_COMMANDS = frozenset({
    "open", "flashlight", "doctor", "quit", "q", "close", "clo", "bdelete", "bd",
    "write", "w", "wq", "qa", "wqa", "edit", "e", "tabnext", "tabn", "tabprev",
    "tabp", "tabnew", "tabc", "tabclose", "tabfirst", "tablast", "registers", "reg",
})


def validate_detect_spec(spec, path, problems):
    if isinstance(spec, str):
        if spec not in ("universal", "opt_in"):
            problems.append(f'{path}: detect string must be "universal" or "opt_in", got {spec!r}')
        return
    if not isinstance(spec, dict) or len(spec) != 1:
        problems.append(
            f"{path}: detect object must contain exactly one of bundle, cli, file, any, all"
        )
        return
    key, value = next(iter(spec.items()))
    if key in ("bundle", "cli", "file"):
        if not isinstance(value, str) or not value.strip():
            problems.append(f"{path}.{key}: must be a non-empty string")
        elif key == "cli" and ("/" in value or any(ch.isspace() for ch in value)):
            problems.append(f"{path}.cli: must be a bare executable name")
    elif key in ("any", "all"):
        if not isinstance(value, list) or not value:
            problems.append(f"{path}.{key}: must be a non-empty array")
            return
        for idx, child in enumerate(value):
            validate_detect_spec(child, f"{path}.{key}[{idx}]", problems)
    else:
        problems.append(f"{path}: unknown detect key {key!r}")


def namespace_ledger_problems(project):
    """Gate 1 CI cross-manifest NamespaceLedger audit across official plugins."""
    problems = []
    manifests = []
    for manifest_path in sorted((project / "Plugins").glob("*/manifest.json")):
        try:
            data = json.loads(manifest_path.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        manifests.append((manifest_path.parent.name, data))

    seen_ids = {}
    command_owners = {}
    bang_owners = {}
    source_owners = {}
    prefix_owners = {}
    alias_owners = {}
    browser_owners = {}
    binding_slots = {}

    for dir_name, data in manifests:
        pid = data.get("id", "")
        label = f"Plugins/{dir_name}/manifest.json"
        if pid in RESERVED_STATUS_NAMESPACES:
            problems.append(f"{label}: plugin id {pid!r} collides with reserved status namespace")
        seen_ids.setdefault(pid, []).append(dir_name)

        if "detect" in data:
            validate_detect_spec(data["detect"], f"{label} detect", problems)

        for cmd in data.get("commands", []):
            word = (cmd.get("command") or "").strip().lower()
            if not word or word in FLASH_TOPICS:
                continue
            if word in RESERVED_BUILTIN_AND_EX_COMMANDS:
                problems.append(f"{label}: command {word!r} collides with Flash builtin/ex command")
            command_owners.setdefault(word, set()).add(pid)

        for bang in data.get("bangs", []):
            token = (bang.get("token") or "").strip().lower()
            if not token or token == "*":
                continue
            if token == "f":
                problems.append(f"{label}: bang !{token} is owned by Flash core")
                continue
            bang_owners.setdefault(token, set()).add(pid)

        for source in data.get("sources", []):
            name = (source.get("name") or "").strip().lower()
            if name:
                source_owners.setdefault(name, set()).add(pid)

        for prefix in (data.get("query") or {}).get("prefixes", []):
            if prefix in RESERVED_QUERY_SIGILS:
                problems.append(f"{label}: query prefix {prefix!r} collides with reserved sigil")
                continue
            prefix_owners.setdefault(prefix, set()).add(pid)

        for token in (data.get("query_aliases") or {}).keys():
            alias_owners.setdefault(token, set()).add(pid)

        for field in ("status_modules", "popups", "widgets", "monitors"):
            for key in sorted((data.get(field) or {}).keys()):
                if not PRESET_KEY_RE.match(key):
                    problems.append(f"{label}: {field} key {key!r} must be lowercase [a-z0-9_-]")

        for engine, bundles in (data.get("browser_engines") or {}).items():
            for bundle_id in bundles:
                browser_owners.setdefault(bundle_id, set()).add(pid)

        sel_bundles = tuple(sorted(data.get("only_bundle_ids") or []))
        sel_terms = bool(data.get("only_terminals", False))
        prio = int(data.get("priority", 25))
        for cmd_key, by_bundle in (data.get("bindings") or {}).items():
            for bundle_id in by_bundle.keys():
                slot = (cmd_key, bundle_id, sel_bundles, sel_terms, prio)
                binding_slots.setdefault(slot, set()).add(pid)

        seen_services = set()
        for svc in data.get("services") or []:
            iface = svc.get("interface", "")
            if not SERVICE_INTERFACE_RE.match(iface):
                problems.append(f"{label}: service interface {iface!r} must match <name>.v<N>")
            if iface in seen_services:
                problems.append(f"{label}: duplicate service interface {iface!r}")
            seen_services.add(iface)

        emit_prefix = f"{pid}:"
        for evt in data.get("emits") or []:
            if not isinstance(evt, str) or not evt.startswith(emit_prefix) or len(evt) == len(emit_prefix):
                problems.append(f"{label}: emitted event {evt!r} must start with {emit_prefix!r}")

    for pid, dirs in sorted(seen_ids.items()):
        if len(dirs) > 1:
            problems.append(f"[namespace_ledger] duplicate plugin id {pid!r} in {', '.join(dirs)}")
    for kind, table in (
        ("command", command_owners),
        ("bang", bang_owners),
        ("source", source_owners),
        ("query prefix", prefix_owners),
        ("query alias", alias_owners),
        ("browser_engines bundle", browser_owners),
    ):
        for key, owners in sorted(table.items()):
            if len(owners) > 1:
                problems.append(
                    f"[namespace_ledger] {kind} {key!r} declared by multiple plugins: {', '.join(sorted(owners))}"
                )
    for slot, owners in sorted(binding_slots.items()):
        if len(owners) > 1:
            cmd_key, bundle_id, _, _, prio = slot
            scope = bundle_id or "*"
            problems.append(
                f"[namespace_ledger] ambiguous binding tie {cmd_key}@{scope} at priority {prio}: {', '.join(sorted(owners))}"
            )
    return problems


def dependency_problems(ws_manifest, crates):
    ws_deps = ws_manifest.get("workspace", {}).get("dependencies", {})
    by_package = {}
    for key, spec in ws_deps.items():
        spec = {"version": spec} if isinstance(spec, str) else spec
        pkg = spec.get("package", key)
        if "version" in spec:
            by_package.setdefault(pkg, []).append(
                (json.dumps(spec["version"]), "Plugins/Cargo.toml [workspace.dependencies]")
            )
    for crate in crates:
        for decl in declarations(crate):
            if not decl.registry:
                continue
            by_package.setdefault(decl.package, []).append(
                (json.dumps(decl.spec.get("version", "*")), decl.where)
            )
    problems = []
    for pkg in sorted(by_package):
        groups = {}
        for value, holder in by_package[pkg]:
            holders = groups.setdefault(value, [])
            if holder not in holders:
                holders.append(holder)
        if len(groups) > 1:
            lines = [f"{pkg} is declared differently"]
            for value, holders in groups.items():
                lines.append(f"  {value}: {', '.join(holders)}")
            problems.append("\n".join(lines))
    return problems


def problems(project):
    ws_manifest, members, crates = load_workspace(project)
    return workspace_problems(project, ws_manifest, members, crates) + dependency_problems(
        ws_manifest, crates
    )


def main():
    project = Path(
        os.environ.get("FLASH_PLUGIN_PROJECT_DIR", Path(__file__).resolve().parent.parent)
    )
    try:
        found = problems(project)
    except CrateError as error:
        print(f"check-plugin-crates: {error}", file=sys.stderr)
        return 1
    if not found:
        return 0
    for problem in found:
        print(f"check-plugin-crates: {problem}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
