#!/usr/bin/env python3
"""Unit tests for Scripts/check-plugin-crates.py."""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location(
    "check_plugin_crates", SCRIPTS / "check-plugin-crates.py"
)
check = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check)


class WorkspaceTree:
    def __init__(self, root):
        self.root = Path(root)
        self.write(
            "Plugins/Cargo.toml",
            textwrap.dedent("""\
                [workspace]
                resolver = "3"
                members = [
                  "sdk/flash-plugin",
                  "sdk/flash-plugin-macros",
                  "sdk/probe",
                  "alpha",
                  "beta",
                ]

                [workspace.lints.rust]
                unsafe_code = "forbid"

                [workspace.dependencies]
                serde_json = "1.0.154"
                tokio = { version = "1.54.1", default-features = false }

                [profile.plugin-dev]
                inherits = "dev"
                opt-level = 2
                panic = "abort"

                [profile.release]
                opt-level = "z"
                lto = true
                panic = "abort"
            """),
        )
        self.write("Plugins/Cargo.lock", "version = 4\n")
        for rel, name in [
            ("sdk/flash-plugin", "flash_plugin"),
            ("sdk/flash-plugin-macros", "flash_plugin_macros"),
            ("sdk/probe", "flash-plugin-probe"),
        ]:
            self.write(
                f"Plugins/{rel}/Cargo.toml",
                f'[package]\nname = "{name}"\nversion = "0.1.0"\n'
                "[lints]\nworkspace = true\n"
                "[dependencies]\nserde_json.workspace = true\ntokio.workspace = true\n",
            )
        for plugin_id, extra in [
            ("alpha", {}),
            ("beta", {"sandbox": False}),
        ]:
            binary = f"flash-plugin-{plugin_id}"
            self.write(
                f"Plugins/{plugin_id}/Cargo.toml",
                f'[package]\nname = "{binary}"\nversion = "0.1.0"\n'
                "[lints]\nworkspace = true\n"
                f'[[bin]]\nname = "{binary}"\npath = "src/main.rs"\n'
                '[dependencies]\nflash_plugin = { path = "../sdk/flash-plugin" }\n',
            )
            self.write(
                f"Plugins/{plugin_id}/src/main.rs",
                "#[flash_plugin::main]\nfn plugin() -> P { P }\n",
            )
            manifest = {"id": plugin_id, "binary": binary, **extra}
            self.write(f"Plugins/{plugin_id}/manifest.json", json.dumps(manifest))
        self.write("Plugins/defaults/manifest.json", json.dumps({"id": "defaults"}))

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def read(self, relative):
        return (self.root / relative).read_text()


class CheckWorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.tree = WorkspaceTree(self.temp.name)

    def problems(self):
        return check.problems(self.tree.root)

    def test_valid_workspace_passes(self):
        self.assertEqual(self.problems(), [])

    def test_missing_profile_fails(self):
        self.tree.write(
            "Plugins/Cargo.toml",
            self.tree.read("Plugins/Cargo.toml").replace(
                '[profile.release]\nopt-level = "z"\nlto = true\npanic = "abort"\n', ""
            ),
        )
        self.assertIn("Plugins/Cargo.toml is missing [profile.release]", self.problems())

    def test_missing_forbid_unsafe_lint_fails(self):
        self.tree.write(
            "Plugins/Cargo.toml",
            self.tree.read("Plugins/Cargo.toml").replace('unsafe_code = "forbid"', 'unsafe_code = "warn"'),
        )
        self.assertTrue(any('unsafe_code = "forbid"' in p for p in self.problems()))

    def test_unwind_panic_is_rejected(self):
        self.tree.write(
            "Plugins/Cargo.toml",
            self.tree.read("Plugins/Cargo.toml").replace('panic = "abort"', 'panic = "unwind"', 1),
        )
        self.assertTrue(any('must set panic = "abort"' in p for p in self.problems()))

    def test_missing_workspace_lints_on_member_is_rejected(self):
        self.tree.write(
            "Plugins/alpha/Cargo.toml",
            self.tree.read("Plugins/alpha/Cargo.toml").replace("[lints]\nworkspace = true\n", ""),
        )
        self.assertTrue(any("must set [lints] workspace = true" in p for p in self.problems()))

    def test_unsafe_code_in_rust_source_is_rejected(self):
        self.tree.write(
            "Plugins/alpha/src/main.rs",
            "#[flash_plugin::main]\nfn plugin() -> P { unsafe { P } }\n",
        )
        self.assertTrue(any("contains forbidden unsafe code" in p for p in self.problems()))

    def test_missing_sdk_member_fails(self):
        self.tree.write(
            "Plugins/Cargo.toml",
            self.tree.read("Plugins/Cargo.toml").replace('  "sdk/probe",\n', ""),
        )
        self.assertTrue(
            any("missing required SDK crate sdk/probe" in p for p in self.problems())
        )

    def test_member_crate_profile_is_rejected(self):
        self.tree.write(
            "Plugins/alpha/Cargo.toml",
            self.tree.read("Plugins/alpha/Cargo.toml") + "\n[profile.release]\nlto = true\n",
        )
        self.assertTrue(any("must not define [profile.*]" in p for p in self.problems()))

    def test_redundant_member_lockfile_is_rejected(self):
        self.tree.write("Plugins/alpha/Cargo.lock", "version = 4\n")
        self.assertTrue(any("Plugins/alpha/Cargo.lock is redundant" in p for p in self.problems()))

    def test_unlisted_member_crate_is_rejected(self):
        self.tree.write(
            "Plugins/gamma/Cargo.toml",
            '[package]\nname = "flash-plugin-gamma"\nversion = "0.1.0"\n',
        )
        self.assertTrue(any("Plugins/gamma/Cargo.toml is not listed" in p for p in self.problems()))

    def test_retired_manifest_fields_are_rejected(self):
        for field, value in [
            ("worker", "sandboxed"),
            ("dylib", "libflash_plugin_alpha.dylib"),
            ("exec", ["./flash-plugin-alpha"]),
            ("install", ["./install.sh"]),
        ]:
            self.tree.write(
                "Plugins/alpha/manifest.json", json.dumps({"id": "alpha", field: value})
            )
            self.assertTrue(
                any(f'declares retired "{field}"' in p for p in self.problems()), field
            )

    def test_retired_directories_are_rejected(self):
        (self.tree.root / "Plugins/sdk/flash-plugin-runner").mkdir(parents=True)
        self.assertTrue(
            any("retired legacy path Plugins/sdk/flash-plugin-runner" in p for p in self.problems())
        )

    def test_cdylib_crate_type_is_rejected(self):
        self.tree.write(
            "Plugins/alpha/Cargo.toml",
            self.tree.read("Plugins/alpha/Cargo.toml") + '[lib]\ncrate-type = ["cdylib"]\n',
        )
        self.assertTrue(any('must not build a "cdylib"' in p for p in self.problems()))

    def test_mismatched_binary_filename_is_rejected(self):
        self.tree.write(
            "Plugins/alpha/manifest.json",
            json.dumps({"id": "alpha", "binary": "flash-plugin-wrong"}),
        )
        self.assertTrue(any("does not match crate [[bin]] targets" in p for p in self.problems()))

    def test_missing_main_macro_is_rejected(self):
        self.tree.write("Plugins/alpha/src/main.rs", "fn main() {}\n")
        self.assertTrue(any("must define entrypoint via #[flash_plugin::main]" in p for p in self.problems()))

    def test_drifted_direct_dependency_version_is_rejected(self):
        self.tree.write(
            "Plugins/alpha/Cargo.toml",
            self.tree.read("Plugins/alpha/Cargo.toml") + 'serde_json = "1.0.99"\n',
        )
        self.assertTrue(any("serde_json is declared differently" in p for p in self.problems()))

    def test_cli_exits_zero_on_valid_and_one_on_drift(self):
        script = SCRIPTS / "check-plugin-crates.py"
        env = {**os.environ, "FLASH_PLUGIN_PROJECT_DIR": str(self.tree.root)}
        ok = subprocess.run([sys.executable, "-I", script], env=env, text=True, capture_output=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        (self.tree.root / "Plugins/Cargo.lock").unlink()
        bad = subprocess.run([sys.executable, "-I", script], env=env, text=True, capture_output=True)
        self.assertEqual(bad.returncode, 1)
        self.assertIn("Plugins/Cargo.lock is missing", bad.stderr)


if __name__ == "__main__":
    unittest.main()
