import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
FRAMEWORK = ROOT / "Frameworks/Dave.xcframework"
PINS = dict(line.split("=", 1) for line in (ROOT / "Native/versions.env").read_text().splitlines()
            if line and not line.startswith("#"))


class NativeProvenanceTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.work = Path(temporary.name)

    def test_shipped_crypto_runtime_reports_pinned_version(self):
        # No system OpenSSL headers or -lcrypto. Resolve the real version
        # function directly from the arm64 archive a consumer receives.
        program = self.work / "version"
        subprocess.run(
            ["xcrun", "clang", "-arch", "arm64", "-x", "c", "-", "-x", "none",
             str(FRAMEWORK / "macos-arm64/libdave_merged.a"), "-o", str(program)],
            input="#include <stdio.h>\nextern const char *OpenSSL_version(int);\n"
                  "int main(void) { puts(OpenSSL_version(0)); return 0; }\n",
            text=True, check=True,
        )
        version = subprocess.check_output([str(program)], text=True)
        self.assertEqual(version.split()[:2], ["OpenSSL", PINS["OPENSSL_VERSION"]])
        linked = subprocess.check_output(["otool", "-L", str(program)], text=True)
        self.assertNotIn("libcrypto.", linked)

    def test_rewritten_manifest_cannot_hide_provenance_drift(self):
        for name in ["BUILD-METADATA.json", "SBOM.spdx.json", "Licenses/OpenSSL-Apache-2.0.txt"]:
            with self.subTest(name=name):
                copy = self.work / Path(name).stem
                shutil.copytree(FRAMEWORK, copy)
                target = copy / name
                before = hashlib.sha256(target.read_bytes()).hexdigest()
                target.write_bytes(target.read_bytes() + b"\n")
                after = hashlib.sha256(target.read_bytes()).hexdigest()
                manifest = copy / "SHA256SUMS"
                manifest.write_text(manifest.read_text().replace(before, after))
                result = subprocess.run(
                    [str(ROOT / "Scripts/verify-native-provenance.sh")],
                    env=dict(os.environ, DAVE_FRAMEWORK_ROOT=str(copy)),
                    capture_output=True, text=True,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("checksum mismatch", result.stderr)

    def test_rebuild_rejects_changed_input_before_extraction_and_refuses_reuse(self):
        (self.work / PINS["LIBDAVE_REVISION"]).write_text("not the pinned source")
        directory = self.work / "reference"

        def rebuild():
            return subprocess.run(
                [str(ROOT / "Scripts/build-native-framework.sh"), "--reference"],
                env=dict(os.environ, DAVE_NATIVE_DOWNLOADS=str(self.work),
                         DAVE_NATIVE_WORK_DIR=str(directory)),
                capture_output=True, text=True,
            )

        result = rebuild()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Checksum mismatch for libdave", result.stderr)
        self.assertFalse((directory / "src/libdave").exists())
        result = rebuild()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("fresh DAVE_NATIVE_WORK_DIR", result.stderr)
