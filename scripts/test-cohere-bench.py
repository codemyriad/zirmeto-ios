#!/usr/bin/env python3
"""Offline tests for rejecting stale, mislabeled and incomplete iOS data."""

import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest

bench = runpy.run_path(str(Path(__file__).with_name("cohere-bench.py")))


class CohereBenchmarkTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.log = self.root / "current.log"
        self.smoke = self.root / "current.json"
        self.out = self.root / "out.json"
        self.out.write_text("old")
        self.run_data = {
            "backendMatchedRequest": True,
            "clips": [{"name": name, "partial": False, "stableAcrossPasses": True}
                      for name in bench["CLIPS"]],
        }
        self.report = {"isSimulatorSmoke": False, "runs": [self.run_data]}

    def write_log(self):
        self.log.write_text("test\nCOHERE_WARM_BENCH_BEGIN\n" + json.dumps(self.report)
                            + "\nCOHERE_WARM_BENCH_END\npassed\n")

    def collect(self, mode="device"):
        bench["collect"](mode, self.log, self.smoke, self.out)

    def test_host_lock_forwards_empty_and_quoted_arguments(self):
        # Stop at the lock boundary so the system Bash runs the real parser
        # without requiring Xcode, a simulator or downloaded models.
        stub = self.root / "env"
        stub.write_text('#!/bin/bash\nprintf "%s\\n" "$@"\n')
        stub.chmod(0o700)
        script = str(Path(__file__).with_name("cohere-bench.sh").resolve())
        for args in ([], ["--simulator", "--out", "my test/report.json"]):
            with self.subTest(args=args):
                result = subprocess.run(
                    ["/bin/bash", script, *args], env={"PATH": str(self.root), "HOME": str(self.root)},
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                lines = result.stdout.splitlines()
                self.assertIn("/usr/bin/lockf", lines)
                self.assertEqual(lines[lines.index(script) + 1:], args)

    def test_device_uses_current_log(self):
        self.smoke.write_text("stale")
        self.write_log()
        self.collect()
        self.assertEqual(json.loads(self.out.read_text()), self.report)

    def test_missing_or_duplicate_result_cannot_reuse_output(self):
        self.log.write_text("Test skipped")
        with self.assertRaises(SystemExit):
            self.collect()
        self.write_log()
        self.log.write_text(self.log.read_text() * 2)
        with self.assertRaises(SystemExit):
            self.collect()
        self.assertEqual(self.out.read_text(), "old")

    def test_simulator_label_required(self):
        self.write_log()
        with self.assertRaises(SystemExit):
            self.collect("simulator")
        self.report["isSimulatorSmoke"] = True
        self.smoke.write_text(json.dumps(self.report))
        self.collect("simulator")
        self.assertEqual(json.loads(self.out.read_text()), self.report)

    def test_rejects_partial_result_and_fallback(self):
        for key in ("partial", "stableAcrossPasses", "backendMatchedRequest"):
            obj = self.run_data if key == "backendMatchedRequest" else self.run_data["clips"][0]
            obj[key] = not obj[key]
            self.write_log()
            with self.assertRaises(SystemExit):
                self.collect()
            obj[key] = not obj[key]
        self.assertEqual(self.out.read_text(), "old")

    def test_rejects_substituted_public_audio(self):
        for name in bench["CLIPS"]:
            (self.root / name).write_bytes(b"wrong audio")
        with self.assertRaisesRegex(SystemExit, "Unexpected digest"):
            bench["verify"](self.root, "installed")


if __name__ == "__main__":
    unittest.main()
