"""Exercise storage ownership without Xcode, Swift builds, or npm downloads."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class StorageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.tmp = self.root / "private temp"
        self.tmp.mkdir()
        self.bin = self.root / "scripts"
        self.bin.mkdir()
        for name in ("test-changes.sh", "build_and_run.sh", "dev-build.py"):
            shutil.copy(Path(__file__).with_name(name), self.bin)
        self.env = dict(os.environ, HOME=str(self.root), TMPDIR=str(self.tmp),
                        PATH=f"{self.bin}:{os.environ['PATH']}", WOVENMATTER_DEV_CACHE_DIR=str(self.root / "keep"))
        self.env.pop("WOVEN_SWIFT_SCRATCH_PATH", None)
        self.stub("git", 'echo "$2"')  # distinct git-dir and common-dir
        self.stub("uname", "echo Darwin")

    def stub(self, name, command):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -eu\n" + command + "\n")
        path.chmod(0o755)

    def invoke(self, script, flag, status=0):
        result = subprocess.run([self.bin / script, flag], env=self.env, cwd=self.root)
        self.assertEqual(result.returncode, status)
        self.assertEqual(list(self.tmp.iterdir()), [])

    @unittest.skipUnless(shutil.which("swiftc"), "Swift compiler unavailable")
    def test_direct_runner_cleans_its_child_on_nonzero_exit(self):
        helper = Path(__file__).resolve().parents[1] / "server/Tests/TestSupport/Fixtures.swift"
        main = self.root / "main.swift"
        main.write_text("""import Foundation
print(testDirectory.path)
try Data("test".utf8).write(to: testDirectory.appendingPathComponent("library.sqlite-wal"))
exit(7)
""")
        probe = self.root / "probe"
        subprocess.run(["swiftc", "-swift-version", "6", helper, main, "-o", probe], check=True)
        result = subprocess.run([probe], env=dict(self.env, WOVEN_TEST_PARENT=str(self.tmp)),
                                stdout=subprocess.PIPE, text=True)
        self.assertEqual(result.returncode, 7)
        self.assertEqual(Path(result.stdout.strip()).parent, self.tmp)
        self.assertEqual(list(self.tmp.iterdir()), [])

    def test_failing_swift_leaves_caller_scratch_and_removes_fixtures(self):
        self.stub("swift", 'touch "$WOVEN_TEST_PARENT/library.sqlite-wal"\n'
                  'mkdir -p "$WOVEN_SWIFT_SCRATCH_PATH"\ntouch "$WOVEN_SWIFT_SCRATCH_PATH/built"\nexit 12')
        self.invoke("test-changes.sh", "--swift", 12)
        self.env["WOVEN_SWIFT_SCRATCH_PATH"] = str(self.root / "mine")
        self.invoke("test-changes.sh", "--swift", 12)
        self.assertTrue((self.root / "mine/built").exists())

    def test_node_runs_away_from_existing_installs(self):
        for package in ("channels", "default-agent"):
            modules = self.root / package / "node_modules"
            modules.mkdir(parents=True)
            (modules / "keep").touch()
        self.stub("with-pinned-node.sh", """
[[ "$PWD" == "$TMPDIR"/* ]]
if [[ "$2" == ci ]]; then
  mkdir node_modules
  if [[ "$PWD" == */channels ]]; then [[ "$*" != *--omit=optional* ]]
  else [[ "$*" == *--omit=optional* ]]; fi
else
  test -d node_modules
  touch "$HOME/${PWD##*/}.tested"
fi""")
        self.invoke("test-changes.sh", "--node")
        for package in ("channels", "default-agent"):
            self.assertTrue((self.root / f"{package}.tested").exists())
            self.assertTrue((self.root / package / "node_modules/keep").exists())

    def test_failed_build_check_has_no_instance_side_effects(self):
        self.stub("xcodebuild", """
while [[ "$1" != -derivedDataPath ]]; do shift; done
[[ "$2" == "$TMPDIR"/* ]]
mkdir -p "$2"
exit 23""")
        self.invoke("build_and_run.sh", "check", 23)
        self.assertFalse((self.root / "keep").exists())
        self.assertFalse((self.root / "Library/Application Support").exists())


if __name__ == "__main__":
    unittest.main()
