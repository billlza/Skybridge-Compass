#!/usr/bin/env python3
"""Exercise name-write preflight without executing any fixture or Apple command."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from check_apple_name_writes import check_source


SCRIPTS = Path(__file__).resolve().parent
CASES = json.loads((SCRIPTS / "fixtures/apple_name_write_cases.json").read_text())


class AppleNameWriteTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        subprocess.run(["git", "init", "-q", self.root], check=True)

    def test_write_signatures_are_reported_and_read_operations_pass(self):
        for filename, source in CASES["writes"]:
            with self.subTest(filename=filename, source=source):
                path = self.root / filename
                path.write_text("\n" + source + "\n")
                with self.assertRaises(ValueError) as failure:
                    check_source(self.root)
                self.assertIn(f"{filename}:2:", str(failure.exception))
                path.unlink()
        for filename, source in CASES["reads"]:
            with self.subTest(filename=filename, source=source):
                (self.root / filename).write_text(source + "\n")
                check_source(self.root)

    def test_git_inventory_includes_new_and_tracked_sources_but_excludes_local_evidence(self):
        (self.root / ".gitignore").write_text("evidence/\n")
        evidence = self.root / "evidence"
        evidence.mkdir()
        filename, source = CASES["writes"][0]
        (evidence / filename).write_text(source)
        check_source(self.root)
        explicit = subprocess.run([sys.executable, SCRIPTS / "check_apple_name_writes.py",
                                   "--file", evidence / filename], capture_output=True, text=True)
        self.assertNotEqual(explicit.returncode, 0)
        self.assertIn("CoreDevice physical rename", explicit.stderr)
        tool = self.root / "run-device"
        tool.write_text("#!/bin/sh\n" + source)
        tool.chmod(0o755)
        for tracked in (False, True):
            with self.subTest(tracked=tracked):
                if tracked:
                    subprocess.run(["git", "add", tool.name], cwd=self.root, check=True)
                with self.assertRaisesRegex(ValueError, "run-device:2:"):
                    check_source(self.root)
        tool.unlink()
        check_source(self.root)

    def test_exported_source_is_checked_without_git_or_a_device(self):
        export = self.root / "export"
        export.mkdir()
        builds = export / ".build"
        builds.mkdir()
        filename, source = CASES["writes"][0]
        (builds / filename).write_text(source)
        check_source(export)
        (export / filename).write_text(source)
        with self.assertRaisesRegex(ValueError, "CoreDevice physical rename"):
            check_source(export)

    def test_apple_entrypoints_reject_an_untracked_writer_before_any_setup(self):
        scripts = self.root / "Scripts"
        scripts.mkdir()
        shutil.copy2(SCRIPTS / "check_apple_name_writes.py", scripts)
        (scripts / "unused.py").write_text(CASES["writes"][1][1])
        # If preflight is missing or late, terminate at the first source call.
        # These stub helpers never invoke Xcode or contact a device.
        for helper in ("signing_entitlements_helpers", "apple_pqc_sdk_probe", "ios_simulator_helpers"):
            (scripts / (helper + ".sh")).write_text('touch "$ROOT_DIR/setup-started"\nexit 41\n')
        for entry in ("run_real_device_file_transfer_smoke", "run_real_device_p2p_remote_smoke",
                      "run_real_device_webrtc_smoke", "run_local_p2p_smoke", "run_local_webrtc_smoke"):
            with self.subTest(entry=entry):
                script = scripts / (entry + ".sh")
                shutil.copy2(SCRIPTS / script.name, script)
                result = subprocess.run(["bash", script], cwd=self.root, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("unused.py:1: CoreDevice physical rename", result.stderr)
                self.assertFalse((self.root / "setup-started").exists())

        for phase in ("before", "after"):
            with self.subTest(phase=phase):
                out = self.root / phase
                command = [sys.executable, SCRIPTS / "check_feature_regression.py", phase,
                           "--root", self.root, "--out", out]
                if phase == "after":
                    command += ["--baseline", self.root / "unused-baseline"]
                result = subprocess.run(command, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("unused.py:1: CoreDevice physical rename", result.stderr)
                self.assertFalse(out.exists())


if __name__ == "__main__":
    unittest.main()
