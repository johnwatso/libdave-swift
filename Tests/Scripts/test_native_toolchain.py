import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
PINS = dict(line.split("=", 1) for line in (ROOT / "Native/versions.env").read_text().splitlines()
            if line and not line.startswith("#"))
VERSION = f"Xcode {PINS['XCODE_VERSION']}\nBuild version {PINS['XCODE_BUILD_VERSION']}"
SDK = PINS["SDK_BUILD_VERSION"]


class NativeToolchainTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.apps = Path(temporary.name)
        for tool, command in {
            "uname": 'echo "$TEST_ARCH"',
            "xcodebuild": 'cat "$DEVELOPER_DIR/version"',
            "xcrun": 'cat "$DEVELOPER_DIR/sdk"',
        }.items():
            stub = self.apps / tool
            stub.write_text(f"#!/bin/sh\n{command}\n")
            stub.chmod(0o755)

    def install(self, name, version=VERSION, sdk=SDK):
        developer = self.apps / f"Xcode{name}.app/Contents/Developer"
        developer.mkdir(parents=True)
        if version:
            (developer / "version").write_text(version)
        if sdk:
            (developer / "sdk").write_text(sdk)
        return developer

    def select(self, arch="arm64"):
        return subprocess.run(
            [ROOT / "Scripts/select-native-xcode.sh", self.apps],
            env=dict(os.environ, PATH=f"{self.apps}:/usr/bin:/bin", TEST_ARCH=arch),
            capture_output=True, text=True,
        )

    def test_selects_exact_pair_despite_broken_and_nonmatching_installs(self):
        self.install("", version=None)
        self.install("_1", version="Xcode 99.0\nBuild version 99A000")
        self.install("_2", sdk="wrong")
        self.install("_3", sdk=None)
        match = self.install("_4 Release")
        result = self.select()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{match}\n")

    def test_no_fallback_for_missing_or_inexact_toolchain(self):
        self.assertNotEqual(self.select().returncode, 0)
        self.install("", version=VERSION + "a")
        self.install("_1", version=VERSION.replace(PINS["XCODE_VERSION"], "99.0"))
        self.install("_2", sdk=SDK + "a")
        result = self.select()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn(PINS["XCODE_BUILD_VERSION"], result.stderr)
        self.assertIn(SDK, result.stderr)

    def test_rejects_intel_even_with_exact_toolchain(self):
        self.install("")
        result = self.select("x86_64")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("requires arm64", result.stderr)
