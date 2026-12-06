#!/usr/bin/env python3
"""Set one dependency's version requirement in the unified Plugins/ Cargo workspace.

Updates `Plugins/Cargo.toml` (`[workspace.dependencies]`) and any member crate that
declares an explicit registry version for the same package (such as
`Plugins/sdk/flash-plugin/Cargo.toml`), then refreshes `Plugins/Cargo.lock` with
`cargo update -p <dependency>`. A full version (`1.55.0`) pins `--precise`; any other
requirement resolves to the newest match.

Restores every edited file if cargo rejects the update. Nothing is committed.

Usage:
  update-plugin-dependency.py <dependency> <requirement>
"""

import copy
import importlib.util
import json
import re
import subprocess
import sys
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "check_plugin_crates", Path(__file__).with_name("check-plugin-crates.py"))
crates = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(crates)
tomllib = crates.tomllib

COMPARATOR = r"(?:[=^~]|[<>]=?)?\s*(?:\d+|\*)(?:\.(?:\d+|\*)){0,2}(?:-[0-9A-Za-z.-]+)?"
REQUIREMENT = re.compile(rf"{COMPARATOR}(?:\s*,\s*{COMPARATOR})*")
FULL_VERSION = re.compile(r"=?\s*(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)")
HEADER = re.compile(r"\s*\[\[?\s*([^\[\]]+?)\s*\]\]?\s*(?:#.*)?")


class Refusal(Exception):
    """A request this script does not carry out; nothing was written."""


def rewritten(text, keys, requirement, tables):
    """Rewrite `key = "…"` and `key = { … version = "…" … }` inside `tables`."""
    names = "|".join(re.escape(key) for key in sorted(keys))
    entry = re.compile(
        rf'(\s*"?(?:{names})"?\s*=\s*(?:\{{[^\n]*?\bversion\s*=\s*)?")[^"\n]*(".*)', re.DOTALL)
    lines = text.splitlines(keepends=True)
    table = ""
    for index, line in enumerate(lines):
        header = HEADER.fullmatch(line.rstrip("\n"))
        if header:
            table = header.group(1)
        elif table in tables or table.rsplit(".", 1)[-1] in tables:
            match = entry.fullmatch(line)
            if match:
                lines[index] = f"{match.group(1)}{requirement}{match.group(2)}"
    return "".join(lines)


def expected_workspace(manifest, package, requirement):
    manifest = copy.deepcopy(manifest)
    ws_deps = manifest.get("workspace", {}).get("dependencies", {})
    for key, spec in ws_deps.items():
        if isinstance(spec, str):
            if key == package:
                ws_deps[key] = requirement
        elif spec.get("package", key) == package:
            spec["version"] = requirement
    return manifest


def expected_crate(manifest, package, requirement):
    manifest = copy.deepcopy(manifest)
    holders = [manifest] + list(manifest.get("target", {}).values())
    for holder in holders:
        for name in crates.DEPENDENCY_TABLES:
            for key, spec in holder.get(name, {}).items():
                if isinstance(spec, str):
                    if key == package:
                        holder[name][key] = requirement
                elif not spec.get("workspace") and spec.get("package", key) == package:
                    spec["version"] = requirement
    return manifest


def lock_changes(before, after):
    def versions(packages):
        found = {}
        for entry in packages:
            found.setdefault(entry["name"], set()).add(entry["version"])
        return found

    old, new = versions(before), versions(after)
    changes = []
    for name in sorted(set(old) | set(new)):
        gone = sorted(old.get(name, set()) - new.get(name, set()))
        came = sorted(new.get(name, set()) - old.get(name, set()))
        if gone or came:
            changes.append(f"{name} {'/'.join(gone) or 'absent'} -> {'/'.join(came) or 'removed'}")
    return changes


def update(project, package, requirement):
    ws_manifest, _members, all_crates = crates.load_workspace(project)
    ws_deps = ws_manifest.get("workspace", {}).get("dependencies", {})

    ws_matches = []
    known = set()
    for key, raw in ws_deps.items():
        spec = {"version": raw} if isinstance(raw, str) else raw
        pkg = spec.get("package", key)
        if "path" not in spec and "git" not in spec and "version" in spec:
            known.add(pkg)
            if pkg == package:
                ws_matches.append((key, spec))

    crate_matches = []
    for crate in all_crates:
        for decl in crates.declarations(crate):
            if decl.registry:
                known.add(decl.package)
                if decl.package == package:
                    crate_matches.append(decl)

    if not ws_matches and not crate_matches:
        raise Refusal(
            f"no plugin crate declares {package}; the registry dependencies are:"
            f" {', '.join(sorted(known))}")
    if not REQUIREMENT.fullmatch(requirement):
        raise Refusal(f"not a version requirement: {requirement!r}")

    originals = {}
    edits = {}
    notes = []

    stale_ws = [(k, s) for k, s in ws_matches if s.get("version") != requirement]
    if stale_ws:
        ws_path = project / "Plugins/Cargo.toml"
        text = ws_path.read_text()
        edit = rewritten(text, {k for k, _ in stale_ws}, requirement, {"workspace.dependencies"})
        try:
            parsed = tomllib.loads(edit)
        except tomllib.TOMLDecodeError:
            parsed = None
        if parsed != expected_workspace(ws_manifest, package, requirement):
            raise Refusal(f"Plugins/Cargo.toml: cannot rewrite {package} in place")
        originals[ws_path] = text
        edits[ws_path] = edit
        for _k, spec in stale_ws:
            notes.append(
                f"  Plugins/Cargo.toml [workspace.dependencies]:"
                f" {json.dumps(spec.get('version', '*'))} -> {json.dumps(requirement)}")

    for crate in all_crates:
        moved = [d for d in crate_matches if d.crate is crate and d.spec.get("version") != requirement]
        if not moved:
            continue
        path = project / crate.directory / "Cargo.toml"
        text = path.read_text()
        edit = rewritten(text, {d.key for d in moved}, requirement, set(crates.DEPENDENCY_TABLES))
        try:
            parsed = tomllib.loads(edit)
        except tomllib.TOMLDecodeError:
            parsed = None
        if parsed != expected_crate(crate.manifest, package, requirement):
            raise Refusal(f"{crate.directory}/Cargo.toml: cannot rewrite {package} in place")
        originals[path] = text
        edits[path] = edit
        for d in moved:
            notes.append(
                f"  {d.crate.directory}/Cargo.toml [{d.table}]:"
                f" {json.dumps(d.spec.get('version', '*'))} -> {json.dumps(requirement)}")

    if not edits:
        print(f"{package} is already {json.dumps(requirement)} across the workspace")
        return

    lock_path = project / "Plugins/Cargo.lock"
    originals[lock_path] = lock_path.read_text()
    precise = FULL_VERSION.fullmatch(requirement)

    def restore():
        for path, text in originals.items():
            path.write_text(text)

    try:
        for path, edit in edits.items():
            path.write_text(edit)
        command = ["cargo", "update", "--package", package]
        if precise:
            command += ["--precise", precise.group(1)]
        result = subprocess.run(
            command, cwd=project / "Plugins", text=True, capture_output=True, check=False)
        if result.returncode:
            raise Refusal(
                f"`{' '.join(command)}` failed in Plugins; every file is restored\n"
                f"{result.stderr.strip()}")
    except BaseException:
        restore()
        raise

    print(f"{package}: version requirement set to {json.dumps(requirement)}")
    for line in notes:
        print(line)
    before = tomllib.loads(originals[lock_path]).get("package", [])
    after = tomllib.loads(lock_path.read_text()).get("package", [])
    moved = lock_changes(before, after)
    print(f"  Plugins/Cargo.lock: {', '.join(moved) if moved else 'unchanged'}")


def main(arguments):
    if len(arguments) != 2:
        print("usage: update-plugin-dependency.py <dependency> <requirement>", file=sys.stderr)
        return 2
    project = crates.project_directory()
    try:
        update(project, *arguments)
        remaining = crates.problems(project)
    except (Refusal, crates.CrateError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    if remaining:
        print("error: the Plugins/ workspace crates disagree:", file=sys.stderr)
        print("\n".join(remaining), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
