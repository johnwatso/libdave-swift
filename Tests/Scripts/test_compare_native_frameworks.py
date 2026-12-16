import hashlib
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest


REPOSITORY_ROOT = pathlib.Path(__file__).resolve().parents[2]
COMPARATOR = REPOSITORY_ROOT / "Scripts" / "compare-native-frameworks.py"


class NativeFrameworkComparisonTests(unittest.TestCase):
    def setUp(self):
        self.temporary_directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary_directory.cleanup)
        temporary_root = pathlib.Path(self.temporary_directory.name)
        self.rebuilt = temporary_root / "rebuilt" / "Dave.xcframework"
        self.shipped = temporary_root / "shipped" / "Dave.xcframework"

        archive = self.rebuilt / "macos-arm64" / "libdave_merged.a"
        archive.parent.mkdir(parents=True)
        archive.write_bytes(b"trusted native archive")
        self.write_manifest(self.rebuilt)
        shutil.copytree(self.rebuilt, self.shipped)

    def write_manifest(self, framework):
        archive = framework / "macos-arm64" / "libdave_merged.a"
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        (framework / "SHA256SUMS").write_text(
            f"{digest}  Frameworks/Dave.xcframework/macos-arm64/libdave_merged.a\n"
        )

    def compare(self):
        return subprocess.run(
            [sys.executable, str(COMPARATOR), str(self.rebuilt), str(self.shipped)],
            capture_output=True,
            check=False,
            text=True,
        )

    def test_identical_frameworks_match(self):
        result = self.compare()

        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rewritten_manifest_cannot_hide_archive_replacement(self):
        (self.shipped / "macos-arm64" / "libdave_merged.a").write_bytes(b"substituted archive")
        self.write_manifest(self.shipped)

        result = self.compare()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("file bytes differ: macos-arm64/libdave_merged.a", result.stderr)

    def test_extra_framework_member_is_rejected(self):
        (self.shipped / "unexpected.dylib").write_bytes(b"substituted executable")

        result = self.compare()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("only in shipped framework: unexpected.dylib", result.stderr)


if __name__ == "__main__":
    unittest.main()
