#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Validate the readiness probe and Compose override without starting a stack."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch, MagicMock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "iris_update", ROOT / "scripts/start-with-iris-update.py")
iris = importlib.util.module_from_spec(spec)
spec.loader.exec_module(iris)
OVERRIDE = ROOT / "examples/docker/compose-hardening.yml"


class DeploymentTest(unittest.TestCase):
    def test_probe_uses_existing_static_page(self):
        # A redirect, error page or partially initialized web app does not
        # report readiness. No access to accounts or external train APIs.
        for status in (200, 302, 404, 500, 503):
            with self.subTest(status=status), patch("http.client.HTTPConnection") as ctor:
                response = MagicMock(status=status)
                ctor.return_value.getresponse.return_value = response
                with self.assertRaises(SystemExit) as result:
                    exec(iris.WEB_PROBE, {})
                self.assertEqual(result.exception.code, 0 if status == 200 else 1)
                ctor.assert_called_once_with("127.0.0.1", 8093, timeout=3)
                ctor.return_value.request.assert_called_once_with("GET", "/offline.html")
                response.read.assert_called_once()
                ctor.return_value.close.assert_called_once()

    @unittest.skipUnless(shutil.which("docker"), "Docker Compose CLI not installed")
    def test_merge_matches_production_layout(self):
        # Representative dummy private deployment. Do not copy real secrets.
        image = "travelynx-local:example"
        mounts = ["./test.conf:/local/travelynx.conf:ro",
                  "./osm:/var/lib/travelynx/osm:ro"]
        base = {
            "services": {
                "db": {"image": "postgres:16", "restart": "unless-stopped",
                       "environment": {"POSTGRES_PASSWORD": "fixture-only"},
                       "volumes": ["db-data:/var/lib/postgresql/data"],
                       "healthcheck": {"test": ["CMD", "pg_isready"]}},
                "web": {"image": image, "restart": "unless-stopped",
                        "ports": ["127.0.0.1:8093:8093"], "volumes": mounts,
                        "depends_on": {"db": {"condition": "service_healthy"}}},
                "worker": {"image": image, "restart": "unless-stopped",
                           "volumes": mounts, "command": "worker", "depends_on": ["web"]},
                "osm-worker": {"image": image, "restart": "unless-stopped",
                               "volumes": mounts, "command": "osmworker", "depends_on": ["web"]},
            },
            "volumes": {"db-data": {}},
        }
        with tempfile.TemporaryDirectory() as directory:
            p = Path(directory) / "docker-compose.yml"
            # JSON is a valid YAML document. Avoid external test dependencies.
            p.write_text(json.dumps(base), encoding="utf-8")
            shutil.copyfile(OVERRIDE, Path(directory) / "docker-compose.override.yml")

            env = os.environ.copy()
            for key in ("COMPOSE_FILE", "COMPOSE_PROJECT_NAME", "COMPOSE_PROFILES", "COMPOSE_ENV_FILES"):
                env.pop(key, None)

            def compose(*args):
                result = subprocess.run(
                    ["docker", "compose", *args, "config", "--format", "json"],
                    cwd=directory, env=env, text=True, capture_output=True, check=True)
                return json.loads(result.stdout)

            original = compose("-f", str(p))
            merged = compose()
        self.assertEqual(set(merged["services"]), set(original["services"]))
        self.assertEqual(merged["volumes"], original["volumes"])
        for name, service in merged["services"].items():
            before = original["services"][name]
            for key in ("image", "volumes", "environment", "ports", "command", "restart"):
                self.assertEqual(service.get(key), before.get(key), (name, key))
            self.assertEqual(service["logging"]["driver"], "local")
            self.assertEqual(service["logging"]["options"], {"max-size": "10m", "max-file": "3"})
        self.assertEqual(merged["services"]["db"]["healthcheck"],
                         original["services"]["db"]["healthcheck"])
        web = merged["services"]["web"]
        self.assertEqual(web["healthcheck"]["test"], ["CMD", "python3", "-c", iris.WEB_PROBE])
        self.assertEqual(web["depends_on"]["db"]["condition"], "service_healthy")
        for name in iris.APP_SERVICES:
            opts = [opt.replace("=", ":") for opt in merged["services"][name]["security_opt"]]
            self.assertIn("no-new-privileges:true", opts)
        for name in ("worker", "osm-worker"):
            self.assertEqual(merged["services"][name]["depends_on"]["web"]["condition"],
                             "service_healthy")


if __name__ == "__main__":
    unittest.main()
