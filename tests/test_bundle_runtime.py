#!/usr/bin/env python3
"""Regression for Mach-O bundles with a dylib suffix and no install name."""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "bundle_runtime", Path(__file__).resolve().parents[1] / "tools/bundle-runtime.py"
)
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class BundleRuntimeTest(unittest.TestCase):
    def test_bundle_first_dependency_is_relocated_and_audited(self):
        with tempfile.TemporaryDirectory(prefix="macremote-runtime-") as temporary:
            root = Path(temporary).resolve()
            frameworks = root / "Frameworks"
            modules = frameworks / "ossl-modules"
            modules.mkdir(parents=True)
            executable_dir = root / "MacOS"
            executable_dir.mkdir()
            source = root / "source.c"
            source.write_text("int dependency(void) { return 42; }\n")
            consumer = root / "consumer.c"
            consumer.write_text("extern int dependency(void); int run(void) { return dependency(); }\n")
            lib = frameworks / "libfixture.dylib"
            provider = modules / "legacy.dylib"
            subprocess.run(["clang", "-dynamiclib", str(source), "-install_name", str(lib),
                            "-o", str(lib)], check=True)
            subprocess.run(["clang", "-bundle", str(consumer), str(lib), "-o", str(provider)],
                           check=True)
            self.assertNotIn(str(lib), runtime.dependencies(lib))
            self.assertIn(str(lib), runtime.dependencies(provider))
            with self.assertRaisesRegex(RuntimeError, "External dependency"):
                runtime.audit(provider, frameworks, executable_dir)

            runtime.relocate(lib, {})
            runtime.relocate(provider, {str(lib): "@loader_path/../libfixture.dylib"})
            self.assertIn("@loader_path/../libfixture.dylib", runtime.dependencies(provider))
            self.assertNotIn(str(lib), runtime.dependencies(provider))
            runtime.audit(lib, frameworks, executable_dir)
            runtime.audit(provider, frameworks, executable_dir)


if __name__ == "__main__":
    unittest.main()
