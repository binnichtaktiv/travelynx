#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Exercise host orchestration with a fake Docker CLI, without live services."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/audit-runtime.sh"
FAKE_DOCKER = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with open(os.environ["AUDIT_TEST_LOG"], "a") as log:
    log.write(json.dumps(args) + "\\n")
if args[:3] == ["compose", "ps", "-q"]:
    print("container-" + args[3])
elif args[0] == "inspect":
    print("sha256:" + args[-1].removeprefix("container-"))
elif args[:2] == ["image", "save"]:
    Path(args[3]).write_bytes(b"test archive")
elif args[0] == "run":
    if "aquasec/trivy:0.77.0" in args:
        if os.environ.get("AUDIT_TEST_FAIL"):
            sys.exit(3)
    print("mock scanner output")
else:
    sys.exit(2)
"""


class AuditRuntimeTest(unittest.TestCase):
    def run_audit(self, fail=False):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            cli = directory / "docker"
            cli.write_text(FAKE_DOCKER)
            cli.chmod(0o755)
            log = directory / "commands.jsonl"
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"],
                       AUDIT_TEST_LOG=str(log))
            if fail:
                env["AUDIT_TEST_FAIL"] = "1"
            result = subprocess.run(["sh", str(SCRIPT)], cwd=tmp, env=env,
                                    capture_output=True, text=True)
            commands = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertEqual(list(directory.glob(".travelynx-audit.*")), [])
            for command in commands:
                self.assertNotIn("/var/run/docker.sock", " ".join(command))
                self.assertNotIn("travelynx.conf", " ".join(command))
            return result, commands

    def test_scans_actual_images(self):
        result, commands = self.run_audit()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([x[-1] for x in commands if x[:2] == ["image", "save"]],
                         ["sha256:web", "sha256:db"])
        scans = [x for x in commands if "aquasec/trivy:0.77.0" in x]
        self.assertEqual(len(scans), 2)
        for scan in scans:
            self.assertIn("--rm", scan)
            self.assertEqual(scan[scan.index("--user") + 1], f"{os.getuid()}:{os.getgid()}")

    def test_failure_is_reported_and_temp_files_removed(self):
        result, commands = self.run_audit(fail=True)
        self.assertEqual(result.returncode, 3)
        self.assertEqual(len([x for x in commands if x[:2] == ["image", "save"]]), 1)


if __name__ == "__main__":
    unittest.main()
