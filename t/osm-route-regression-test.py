"""Offline checks for the real-graph regression runner."""
# SPDX-License-Identifier: AGPL-3.0-or-later
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location(
    "regression", Path(__file__).resolve().parents[1] / "scripts/osm-route-regression.py")
regression = importlib.util.module_from_spec(spec)
spec.loader.exec_module(regression)


class RegressionTest(unittest.TestCase):
    def setUp(self):
        self.stops = [(52, 8), (52, 8.02), (52, 8.04)]
        self.names = ("A", "B", "C")
        self.points = [(52, 8 + n * .01) for n in range(5)]
        self.result = {"ok": True, "polyline": self.points, "stop_indices": [0, 2, 4]}

    def validate(self, result):
        return regression.validate_result(result, self.names, self.stops, 2, 4)

    def test_plausible_route(self):
        km, count = self.validate(self.result)
        self.assertAlmostEqual(km, 2.74, places=2)
        self.assertEqual(count, 5)

    def test_reject_bad_routes(self):
        for changes in (
            {"ok": False, "reason": "no connection"},
            {"ok": 1},
            {"polyline": list(self.stops), "stop_indices": [0, 1, 2]},
            {"polyline": [(b, a) for a, b in self.points]},
            {"polyline": [*self.points[:-1], (52, float("nan"))]},
            {"polyline": [*self.points[:-1], (52, 190)]},
            {"stop_indices": [0, 4, 2]},
            {"stop_indices": [0, 0, 4]},
            {"stop_indices": [0, 2]},
            {"stop_indices": [0, 2, 5]},
            {"stop_indices": [0, 3, 4]},  # Wrong station by ~685 m.
            {"stop_indices": [False, 2, 4]},
            {"polyline": [self.points[0], (52.1, 8), *self.points[2:]]},
        ):
            with self.subTest(changes=changes):
                with self.assertRaises(ValueError):
                    self.validate({**self.result, **changes})

    def test_public_cases_and_station_resolution(self):
        names = regression.CASES["ruhr-rhine"][0]
        self.assertEqual(len(names), 12)
        # Mock IRIS coordinates deliberately rather than using recorded trips.
        fixture = {name: [[51, 7 + i * .01]] for i, name in enumerate(names)}
        self.assertEqual(regression.resolve_stops(names, fixture),
                         [(51, 7 + i * .01) for i in range(len(names))])
        self.assertEqual(regression.resolve_stops(["A"], {"A": [[51, 7], [51, 7]]}),
                         [(51, 7)])
        for installed in ({}, {"A": [[51, 7], [53, 8]]}, {"A": [[200, 8]]}):
            with self.assertRaises(ValueError):
                regression.resolve_stops(["A"], installed)
        self.assertEqual(len(regression.CASES), 5)
        for route, low, high in regression.CASES.values():
            self.assertGreaterEqual(len(route), 2)
            self.assertLess(low, high)

    def test_iris_request(self):
        output = {"Köln Messe/Deutz": [[50.9, 6.9]]}
        with mock.patch.object(subprocess, "run",
                               return_value=subprocess.CompletedProcess(
                                   [], 0, json.dumps(output), "")) as run:
            self.assertEqual(regression.iris_stations(set(output)), output)
            self.assertEqual(json.loads(run.call_args.kwargs["input"]), list(output))
        with mock.patch.object(subprocess, "run") as run:
            self.assertEqual(regression.iris_stations(set()), {})
            run.assert_not_called()

    def test_iris_perl_bridge(self):
        # Exercise the actual Perl bridge without needing CPAN or the
        # network. The real station module uses the same tuple layout.
        with tempfile.TemporaryDirectory() as tmp:
            module = Path(tmp) / "Travel/Status/DE/IRIS/Stations.pm"
            module.parent.mkdir(parents=True)
            module.write_text(
                "package Travel::Status::DE::IRIS::Stations; use utf8; "
                "sub get_stations { (['KKDZ', 'Köln Messe/Deutz', 1, 6.9, 50.9], "
                "['OTHER', 'Other', 2, 8, 52]) } 1;", encoding="utf-8")
            perl5lib = os.pathsep.join(filter(None, (tmp, os.environ.get("PERL5LIB"))))
            with mock.patch.dict(os.environ, {"PERL5LIB": perl5lib}):
                self.assertEqual(regression.iris_stations({"Köln Messe/Deutz"}),
                                 {"Köln Messe/Deutz": [[50.9, 6.9]]})

    def test_actual_router_cli_read_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            graph = Path(tmp) / "rail.sqlite"
            with contextlib.closing(sqlite3.connect(graph)) as db:
                db.executescript(
                    "CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL);"
                    "CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL);"
                    "CREATE TABLE metadata(key TEXT,value TEXT);")
                db.executemany("INSERT INTO nodes VALUES (?,?,?)",
                               [(i, *p) for i, p in enumerate(self.points, 1)])
                db.executemany("INSERT INTO edges VALUES (?,?,1)",
                               [(i, i+1) for i in range(1, 5)]
                               + [(i+1, i) for i in range(1, 5)])
                db.commit()
            checksum = hashlib.sha256(graph.read_bytes()).digest()
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertTrue(regression.run_case(
                    graph, "fixture", self.names, self.stops, 2, 4, 10))
            self.assertIn("OK:", out.getvalue())
            self.assertEqual(hashlib.sha256(graph.read_bytes()).digest(), checksum)
            self.assertEqual(list(Path(tmp).iterdir()), [graph])

    def test_timeout_and_failure(self):
        for error in (subprocess.TimeoutExpired("router", 1),
                      subprocess.CalledProcessError(1, "router", stderr="failure")):
            with mock.patch.object(subprocess, "run", side_effect=error):
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    self.assertFalse(regression.run_case(
                        "fixture", "fixture", self.names, self.stops, 2, 4, 1))
                self.assertIn("ERROR", out.getvalue())


if __name__ == "__main__":
    unittest.main()
