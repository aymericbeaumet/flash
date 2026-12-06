#!/usr/bin/env python3
"""Exercise atomic standalone plugin binary publication with real Mach-O signatures."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class PluginPublicationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        scripts = self.root / "Scripts"
        scripts.mkdir()
        shutil.copy(Path(__file__).with_name("build-plugins.sh"), scripts)
        shutil.copy(Path(__file__).with_name("_common.sh"), scripts)

        (self.root / "Plugins").mkdir(parents=True)
        (self.root / "Plugins/Cargo.toml").write_text("[workspace]\nmembers = []\n")

        alpha = self.root / "Plugins/alpha"
        alpha.mkdir(parents=True)
        (alpha / "Cargo.toml").write_text(
            '[package]\nname = "flash-plugin-alpha"\nversion = "0.1.0"\n'
            '[[bin]]\nname = "flash-plugin-alpha"\npath = "src/main.rs"\n'
        )
        (alpha / "manifest.json").write_text(
            '{"id": "alpha", "binary": "flash-plugin-alpha"}\n'
        )

        beta = self.root / "Plugins/beta"
        beta.mkdir(parents=True)
        (beta / "Cargo.toml").write_text(
            '[package]\nname = "flash-plugin-beta"\nversion = "0.1.0"\n'
            '[[bin]]\nname = "flash-plugin-beta"\npath = "src/main.rs"\n'
        )
        (beta / "manifest.json").write_text(
            '{"id": "beta", "sandbox": false, "binary": "flash-plugin-beta"}\n'
        )

        target = self.root / "build/plugin-target/plugin-dev"
        target.mkdir(parents=True)
        self.alpha_src = target / "flash-plugin-alpha"
        self.beta_src = target / "flash-plugin-beta"
        self.alpha_dst = self.root / "Plugins/alpha/flash-plugin-alpha"
        self.beta_dst = self.root / "Plugins/beta/flash-plugin-beta"
        self.compile_exe(0, source=self.alpha_src)
        self.compile_exe(2, source=self.beta_src)

        mock_bin = self.root / "bin"
        mock_bin.mkdir()
        cargo = mock_bin / "cargo"
        cargo.write_text("#!/bin/sh\nexit 0\n")
        cargo.chmod(0o755)
        codesign = mock_bin / "codesign"
        codesign.write_text(
            '#!/bin/sh\nif [ "$1" = --force ]; then\n'
            '  for arg in "$@"; do\n'
            '    case "$arg" in *Plugins/*) exit 97;; esac\n'
            '  done\nfi\nexec /usr/bin/codesign "$@"\n'
        )
        codesign.chmod(0o755)
        self.env = dict(
            os.environ,
            PATH=f"{mock_bin}:{os.environ['PATH']}",
            DEV_PLUGIN_SIGN_IDENTITY=os.environ.get("DEV_PLUGIN_SIGN_IDENTITY") or "-",
        )

    def compile_exe(self, result, source, architecture=None):
        arguments = ["cc"]
        if architecture:
            arguments += ["-arch", architecture]
        subprocess.run(
            arguments + ["-x", "c", "-", "-o", str(source)],
            input=f"int main(void) {{ return {result}; }}\n",
            text=True,
            capture_output=True,
            check=True,
        )

    def run_build(self, mode="dev", *extra):
        return subprocess.run(
            ["bash", "Scripts/build-plugins.sh", mode, *extra],
            cwd=self.root,
            env=self.env,
            text=True,
            capture_output=True,
        )

    def build(self):
        result = self.run_build("dev")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_standalone_binaries_are_published_and_stale_artifacts_removed(self):
        stale_runner = self.root / "Plugins/flash-plugin-runner"
        stale_sb = self.root / "Plugins/flash-plugins"
        stale_host = self.root / "Plugins/flash-plugins-host"
        stale_dylib = self.root / "Plugins/alpha/libflash_plugin_alpha.dylib"
        for stale in (stale_runner, stale_sb, stale_host, stale_dylib):
            stale.write_bytes(b"stale")

        self.build()
        self.assertTrue(self.alpha_dst.is_file())
        self.assertTrue(self.beta_dst.is_file())
        for stale in (stale_runner, stale_sb, stale_host, stale_dylib):
            self.assertFalse(stale.exists(), str(stale))
        self.assertEqual(subprocess.run([self.alpha_dst]).returncode, 0)
        self.assertEqual(subprocess.run([self.beta_dst]).returncode, 2)

    def test_release_publishes_universal_binaries_without_touching_live_plugins(self):
        self.build()
        live_alpha_inode = self.alpha_dst.stat().st_ino
        live_alpha_bytes = self.alpha_dst.read_bytes()
        for target, architecture in [("aarch64", "arm64"), ("x86_64", "x86_64")]:
            directory = self.root / f"build/plugin-target/{target}-apple-darwin/release"
            directory.mkdir(parents=True)
            self.compile_exe(
                0, source=directory / "flash-plugin-alpha", architecture=architecture
            )
            self.compile_exe(
                2, source=directory / "flash-plugin-beta", architecture=architecture
            )

        result = self.run_build("release")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.alpha_dst.stat().st_ino, live_alpha_inode)
        self.assertEqual(self.alpha_dst.read_bytes(), live_alpha_bytes)
        for rel in [
            "alpha/flash-plugin-alpha",
            "beta/flash-plugin-beta",
        ]:
            artifact = self.root / "build/plugin-release" / rel
            self.assertTrue(artifact.is_file(), rel)
            archs = subprocess.check_output(["lipo", "-archs", str(artifact)], text=True)
            self.assertEqual(set(archs.split()), {"arm64", "x86_64"}, rel)

    def test_unchanged_build_preserves_published_inodes(self):
        self.build()
        alpha_inode = self.alpha_dst.stat().st_ino
        beta_inode = self.beta_dst.stat().st_ino
        self.build()
        self.assertEqual(self.alpha_dst.stat().st_ino, alpha_inode)
        self.assertEqual(self.beta_dst.stat().st_ino, beta_inode)

    def test_changed_code_replaces_published_inode_independently(self):
        self.build()
        alpha_inode = self.alpha_dst.stat().st_ino
        beta_inode = self.beta_dst.stat().st_ino
        self.compile_exe(99, source=self.alpha_src)
        self.build()
        self.assertNotEqual(self.alpha_dst.stat().st_ino, alpha_inode)
        self.assertEqual(self.beta_dst.stat().st_ino, beta_inode)

    def test_manifest_declaring_binary_without_a_crate_fails_the_build(self):
        orphan = self.root / "Plugins/orphan"
        orphan.mkdir(parents=True)
        (orphan / "manifest.json").write_text('{"id": "orphan", "binary": "flash-plugin-orphan"}\n')
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("nothing builds its binary", result.stdout + result.stderr)

    def test_manifest_declaring_obsolete_fields_fails_the_build(self):
        legacy = self.root / "Plugins/legacy"
        legacy.mkdir(parents=True)
        for field, value in [
            ("worker", '"sandboxed"'),
            ("dylib", '"libflash_plugin_legacy.dylib"'),
            ("exec", '["./flash-plugin-legacy"]'),
            ("install", '["./install.sh"]'),
        ]:
            (legacy / "manifest.json").write_text(f'{{"id": "legacy", "{field}": {value}}}\n')
            result = self.run_build()
            self.assertNotEqual(result.returncode, 0, field)
            self.assertIn("obsolete", result.stdout + result.stderr, field)

    def test_dev_builds_sign_with_the_stable_identity_the_keychain_holds(self):
        mock_bin = self.root / "bin"
        signed = self.root / "signed-with"
        codesign = mock_bin / "codesign"
        codesign.write_text(
            '#!/bin/sh\nif [ "$1" = --force ]; then\n'
            f'  printf "%s\\n" "$3" >> "{signed}"\n'
            '  exit 0\nfi\nexec /usr/bin/codesign "$@"\n'
        )
        security = mock_bin / "security"
        env = {k: v for k, v in self.env.items() if k != "DEV_PLUGIN_SIGN_IDENTITY"}
        for listed, expected in [('  1) 0123 "Flash Dev"\n', ["Flash Dev"]), ("", [])]:
            security.write_text(f"#!/bin/sh\nprintf '%s' '{listed}'\n")
            security.chmod(0o755)
            signed.unlink(missing_ok=True)
            result = subprocess.run(
                ["bash", "Scripts/build-plugins.sh", "dev"],
                cwd=self.root,
                env=env,
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(
                signed.read_text().splitlines() if signed.exists() else [], expected
            )


if __name__ == "__main__":
    unittest.main()
