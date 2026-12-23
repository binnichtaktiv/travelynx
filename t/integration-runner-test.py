#!/usr/bin/env python3
"""Exercise the host runner's isolation and cleanup, without Docker."""
# SPDX-License-Identifier: AGPL-3.0-or-later
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "scripts/run-integration-tests.sh"


class RunnerTest(unittest.TestCase):
    def run_mock(self, fail="", cleanup_fail=False, files=(), invalid=False):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            executable = folder / "docker"
            executable.write_text(
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                "args = sys.argv[1:]\n"
                "with open(os.environ['FAKE_DOCKER_LOG'], 'a') as log:\n"
                "    log.write(json.dumps(args) + '\\n')\n"
                "command = args[args.index('-f') + 2]\n"
                "if command == 'down' and os.environ['FAKE_CLEANUP_FAIL'] == '1':\n"
                "    sys.exit(8)\n"
                "sys.exit(7 if command == os.environ['FAKE_DOCKER_FAIL'] else 0)\n"
            )
            executable.chmod(0o755)
            log = folder / "calls.jsonl"
            env = dict(os.environ, PATH=f"{work}:{os.environ['PATH']}",
                       TMPDIR=work, FAKE_DOCKER_LOG=str(log), FAKE_DOCKER_FAIL=fail,
                       FAKE_CLEANUP_FAIL=str(int(cleanup_fail)),
                       COMPOSE_PROJECT_NAME="travelynx",
                       COMPOSE_FILE="/production/docker-compose.yml")
            result = subprocess.run(["sh", str(RUNNER), *files], cwd=work, env=env,
                                    capture_output=True, text=True)
            if invalid:
                self.assertEqual(result.returncode, 2)
                self.assertFalse(log.exists(), "invalid arguments must not invoke Docker")
                return
            self.assertTrue(log.exists(), result.stderr)
            calls = [json.loads(line) for line in log.read_text().splitlines()]
        projects = set()
        commands = []
        for args in calls:
            self.assertEqual(args[:5], ["compose", "--env-file", "/dev/null",
                                        "--project-directory", str(ROOT)])
            self.assertEqual(args[5], "--project-name")
            self.assertRegex(args[6], r"^travelynx-test-[a-z0-9]+$")
            projects.add(args[6])
            self.assertEqual(args[7:9], ["-f", str(ROOT / "examples/docker/compose-test.yml")])
            commands.append(args[9:])
        self.assertEqual(len(projects), 1)
        self.assertEqual(commands[0], ["up", "-d", "--wait", "--wait-timeout", "90", "postgres"])
        self.assertEqual(commands[-1], ["down", "--volumes", "--remove-orphans"])
        return result, commands, projects.pop()

    def test_required_read_only_source_inputs(self):
        compose = (ROOT / "examples/docker/compose-test.yml").read_text()
        # The production image deliberately omits the Dockerfile and may
        # lack the external dataset. Do not mount the entire source tree.
        for source, target in [
            ("./t", "/app/t"),
            ("./Dockerfile", "/app/Dockerfile"),
            ("./t/fixtures/dbdb", "/app/ext/dbdb"),
            ("./.github/travelynx.conf", "/local/travelynx.conf"),
        ]:
            with self.subTest(source=source):
                self.assertIn(f"source: {source}\n        target: {target}\n"
                              "        read_only: true\n        bind:\n"
                              "          create_host_path: false", compose)
                self.assertTrue((ROOT / source).exists())
        self.assertIn('TRAVELYNX_TEST_DBDB_FIXTURE: "1"', compose)
        self.assertTrue((ROOT / "t/fixtures/dbdb/s/KA.txt").is_file())
        self.assertNotIn("source: ./travelynx.conf", compose)
        self.assertNotIn("source: ./osm", compose)

    def test_success_and_unique_projects(self):
        result, calls, project = self.run_mock()
        self.assertEqual(result.returncode, 0)
        self.assertEqual(calls[1], ["run", "--rm", "--no-deps", "tests"])
        self.assertNotEqual(project, self.run_mock()[2])

    def test_selected_tests_use_same_guard_and_cleanup(self):
        files = ("t/journey-stats.t", "t/registration.t")
        result, calls, _ = self.run_mock(files=files, fail="run")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(calls[1], ["run", "--rm", "--no-deps", "-e",
                                   "TRAVELYNX_TEST_FILES=" + " ".join(files), "tests"])
        compose = (ROOT / "examples/docker/compose-test.yml").read_text()
        self.assertLess(compose.index("Isolated test database verified"),
                        compose.index("exec prove -l"))
        self.assertIn('exec prove -l "$$@"', compose)

    def test_invalid_selection_rejected_before_docker(self):
        for file in ("--exec", "t/../t/security.t", "t/*.t",
                     "t/a b.t", "t/does-not-exist.t"):
            with self.subTest(file=file):
                self.run_mock(files=(file,), invalid=True)

    def test_failed_tests_cleanup(self):
        result, calls, _ = self.run_mock(fail="run")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(len(calls), 3)

    def test_database_start_failure_cleanup(self):
        result, calls, _ = self.run_mock(fail="up")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(len(calls), 2)

    def test_cleanup_failure_visible(self):
        result, _, project = self.run_mock(cleanup_fail=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(project, result.stderr)
        self.assertIn("cleanup failed", result.stderr)


if __name__ == "__main__":
    unittest.main()
