#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Offline tests: no Docker daemon, CPAN requests, or production data."""
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "iris_update", Path(__file__).resolve().parents[1] / "scripts/start-with-iris-update.py")
iris = importlib.util.module_from_spec(spec)
spec.loader.exec_module(iris)

PACKAGE = b"test archive"
RELEASE = {
    "distribution": iris.DIST, "status": "latest", "maturity": "released",
    "authorized": True, "version": "2.06",
    "download_url": "https://cpan.metacpan.org/authors/id/D/DE/DERF/Travel-Status-DE-IRIS-2.06.tar.gz",
    "checksum_sha256": hashlib.sha256(PACKAGE).hexdigest(),
}
OLD = (iris.version("2.05"), iris.version("2.05"), 10000)
NEW = (iris.version("2.06"), iris.version("2.06"), 10100)
IMAGE = "travelynx-local:2.22.11"
ID = "sha256:old"


class IrisUpdateTest(unittest.TestCase):
    def test_release_and_checksum(self):
        with patch.object(iris, "fetch", return_value=json.dumps(RELEASE).encode()):
            self.assertEqual(iris.latest_release(), RELEASE)
        with patch.object(iris, "fetch", return_value=PACKAGE):
            self.assertEqual(iris.archive(RELEASE), PACKAGE)
        with patch.object(iris, "fetch", return_value=b"wrong"):
            with self.assertRaisesRegex(ValueError, "checksum"):
                iris.archive(RELEASE)

    def test_untrusted_or_development_release(self):
        for other in ({"authorized": False}, {"maturity": "developer"},
                      {"distribution": "Other-Package"},
                      {"download_url": "http://cpan.metacpan.org/authors/id/bad"},
                      {"download_url": "https://other.invalid/authors/id/bad"},
                      {"version": "2.06_01"}, {"checksum_sha256": None}):
            with self.subTest(other=other), patch.object(
                    iris, "fetch", return_value=json.dumps({**RELEASE, **other}).encode()):
                with self.assertRaises((ValueError, TypeError)):
                    iris.latest_release()

    def test_check_new_unchanged_older_and_unavailable(self):
        with patch.object(iris, "image_id", return_value=ID), \
             patch.object(iris, "installed", return_value=OLD), \
             patch.object(iris, "latest_release", return_value=RELEASE) as release, \
             patch.object(iris, "prepare_update", return_value="candidate") as prepare:
            self.assertEqual(iris.check_update(IMAGE), ("candidate", ID))
            prepare.assert_called_once_with(IMAGE, ID, OLD, RELEASE)
            prepare.reset_mock()
            for v in ("2.05", "2.04"):
                release.return_value = {**RELEASE, "version": v}
                self.assertIsNone(iris.check_update(IMAGE))
            release.side_effect = TimeoutError("offline")
            self.assertIsNone(iris.check_update(IMAGE))
            prepare.assert_not_called()

    def test_candidate_checks_and_cleanup(self):
        for new in (NEW, (NEW[0], iris.version("2.04"), 10000),
                    (OLD[0], OLD[1], 10000), (NEW[0], NEW[1], 1)):
            with self.subTest(new=new), patch.object(iris, "run") as run, \
                 patch.object(iris, "output", return_value="0"), \
                 patch.object(iris, "image_id", return_value=ID), \
                 patch.object(iris, "archive", return_value=PACKAGE), \
                 patch.object(iris, "installed", return_value=new):
                if new == NEW:
                    candidate = iris.prepare_update(IMAGE, ID, OLD, RELEASE)
                    self.assertTrue(candidate.startswith("travelynx-iris-candidate:"))
                    # No running application or target image is touched in preparation.
                    self.assertFalse(any("compose" in c.args for c in run.call_args_list))
                    self.assertFalse(any(c.args[-1] == IMAGE for c in run.call_args_list))
                else:
                    with self.assertRaises(ValueError):
                        iris.prepare_update(IMAGE, ID, OLD, RELEASE)
                    self.assertTrue(any(c.args[:3] == ("docker", "image", "rm")
                                        and c.args[3].startswith("travelynx-iris-candidate:")
                                        for c in run.call_args_list))
                self.assertTrue(run.call_args.args[3].startswith("travelynx-iris-base:"))

    def test_candidate_preserves_nonroot_user(self):
        for candidate_user in ("travelynx", "0"):
            with self.subTest(candidate_user=candidate_user), \
                 patch.object(iris, "run") as run, \
                 patch.object(iris, "output", side_effect=["travelynx", candidate_user]), \
                 patch.object(iris, "image_id", return_value=ID), \
                 patch.object(iris, "archive", return_value=PACKAGE), \
                 patch.object(iris, "installed", return_value=NEW) as installed:
                if candidate_user == "travelynx":
                    iris.prepare_update(IMAGE, ID, OLD, RELEASE)
                    installed.assert_called_once()
                else:
                    with self.assertRaisesRegex(ValueError, "runtime user"):
                        iris.prepare_update(IMAGE, ID, OLD, RELEASE)
                    installed.assert_not_called()
                    self.assertTrue(any(c.args[:3] == ("docker", "image", "rm")
                                        and c.args[3].startswith("travelynx-iris-candidate:")
                                        for c in run.call_args_list))
                builds = [c.args for c in run.call_args_list if c.args[:2] == ("docker", "build")]
                self.assertEqual(len(builds), 1)
                self.assertIn("IRIS_RUNTIME_USER=travelynx", builds[0])
                self.assertFalse(any("compose" in c.args for c in run.call_args_list))

    def test_candidate_dependency_failure_keeps_current_image(self):
        def command(*args, **kwargs):
            if args[:2] == ("docker", "run"):
                self.assertIn("--network", args)
                self.assertIn("none", args)
                self.assertIn("check-dependencies.pl", args[-1])
                raise subprocess.CalledProcessError(1, args)

        with patch.object(iris, "run", side_effect=command) as run, \
             patch.object(iris, "output", return_value="travelynx"), \
             patch.object(iris, "image_id", return_value=ID), \
             patch.object(iris, "archive", return_value=PACKAGE), \
             patch.object(iris, "installed", return_value=NEW):
            with self.assertRaises(subprocess.CalledProcessError):
                iris.prepare_update(IMAGE, ID, OLD, RELEASE)
            self.assertFalse(any("compose" in c.args for c in run.call_args_list))
            self.assertFalse(any(c.args[:2] == ("docker", "tag") and c.args[-1] == IMAGE
                                 for c in run.call_args_list))
            self.assertTrue(any(c.args[:3] == ("docker", "image", "rm")
                                and c.args[3].startswith("travelynx-iris-candidate:")
                                for c in run.call_args_list))

    def test_failed_build_keeps_current_image(self):
        def command(*args, **kwargs):
            if args[:2] == ("docker", "build"):
                raise subprocess.CalledProcessError(1, args)
        with patch.object(iris, "run", side_effect=command) as run, \
             patch.object(iris, "output", return_value="0"), \
             patch.object(iris, "archive", return_value=PACKAGE):
            with self.assertRaises(subprocess.CalledProcessError):
                iris.prepare_update(IMAGE, ID, OLD, RELEASE)
            self.assertFalse(any("compose" in c.args for c in run.call_args_list))
            self.assertFalse(any(c.args[-1] == IMAGE for c in run.call_args_list))

    def test_start_database_preserved_workers_after_web(self):
        commands = []
        def command(*args, **kwargs):
            commands.append(args)
        with patch.object(iris, "run", side_effect=command), \
             patch.object(iris, "image_id", return_value=ID), \
             patch.object(iris, "wait_for_web", side_effect=lambda: commands.append(("web-ready",))):
            iris.start_stack(IMAGE, ("candidate", ID))
        self.assertIn("--no-recreate", commands[0])
        self.assertIn("--wait", commands[0])
        self.assertEqual(commands[0][-1], "db")
        self.assertEqual(commands[2], ("docker", "compose", "stop", "worker", "osm-worker"))
        self.assertEqual(commands[3], ("docker", "tag", "candidate", IMAGE))
        self.assertEqual(commands[-2], ("web-ready",))
        self.assertEqual(commands[-1][-2:], ("worker", "osm-worker"))
        self.assertIn("--no-deps", commands[-1])

    def test_unchanged_start_does_not_stop_or_tag(self):
        with patch.object(iris, "run") as run, patch.object(iris, "wait_for_web"), \
             patch.object(iris, "deployed_image_differs", return_value=False):
            iris.start_stack(IMAGE, None)
        self.assertEqual(len(run.call_args_list), 3)
        self.assertFalse(any("stop" in c.args or "tag" in c.args for c in run.call_args_list))

    def test_web_failure_does_not_start_workers(self):
        with patch.object(iris, "run") as run, patch.object(
                iris, "wait_for_web", side_effect=RuntimeError("not ready")), \
             patch.object(iris, "deployed_image_differs", return_value=False):
            with self.assertRaises(RuntimeError):
                iris.start_stack(IMAGE, None)
            self.assertEqual(run.call_args.args[-1], "web")

    def test_unhealthy_web_does_not_start_workers(self):
        def command(*args, **kwargs):
            if args[:3] == ("docker", "compose", "up") and args[-1] == "web":
                raise subprocess.CalledProcessError(1, args)
        with patch.object(iris, "run", side_effect=command) as run, \
             patch.object(iris, "wait_for_web") as wait, \
             patch.object(iris, "deployed_image_differs", return_value=True):
            with self.assertRaises(subprocess.CalledProcessError):
                iris.start_stack(IMAGE, None)
        self.assertEqual(len(run.call_args_list), 3)
        self.assertEqual(run.call_args_list[1].args,
                         ("docker", "compose", "stop", "worker", "osm-worker"))
        self.assertEqual(run.call_args.args[-1], "web")
        wait.assert_not_called()

    def test_source_update_stops_old_workers_before_web(self):
        with patch.object(iris, "run") as run, patch.object(iris, "wait_for_web"), \
             patch.object(iris, "deployed_image_differs", return_value=True):
            iris.start_stack(IMAGE, None)
        commands = [c.args for c in run.call_args_list]
        self.assertEqual(commands[1], ("docker", "compose", "stop", "worker", "osm-worker"))
        self.assertEqual(commands[2][-1], "web")
        self.assertIn("--wait", commands[2])
        self.assertEqual(commands[3][-2:], ("worker", "osm-worker"))

    def test_deployed_images(self):
        # Empty service (not created yet), matching ID and stale ID.
        for ids, expected in (([], False), (["sha256:new"], False),
                              (["sha256:old"], True)):
            def docker_output(*args):
                if args[:3] == ("docker", "compose", "ps"):
                    return "container" if ids and args[-1] == "web" else ""
                if args[:2] == ("docker", "inspect"):
                    return ids[0]
                self.fail(f"unexpected command: {args}")
            with patch.object(iris, "image_id", return_value="sha256:new"), \
                 patch.object(iris, "output", side_effect=docker_output):
                self.assertEqual(iris.deployed_image_differs(IMAGE), expected)

    def test_wrong_compose_images_rejected(self):
        for images in ((IMAGE, "other:latest", IMAGE), ("postgres:16",) * 3):
            config = {"services": {name: {"image": img}
                                  for name, img in zip(iris.APP_SERVICES, images)}}
            with patch.object(iris, "output", return_value=json.dumps(config)):
                with self.assertRaises(ValueError):
                    iris.configured_image()


if __name__ == "__main__":
    unittest.main()
