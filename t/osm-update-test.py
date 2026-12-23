#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
import argparse
from contextlib import closing
import datetime as dt
import fcntl
import importlib.util
import pathlib
import sqlite3
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch, Mock

spec = importlib.util.spec_from_file_location("update_osm", pathlib.Path(__file__).parents[1] / "scripts/update-osm.py")
osm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(osm)
import_graph_real = osm.import_graph
UTC = dt.timezone.utc
NOW = dt.datetime(2026, 12, 22, 6, 15, tzinfo=UTC)


def graph(path, imported, source="germany-latest.osm.pbf", count=10):
    # The sqlite3 transaction context commits/rolls back, but does not close
    # the connection. Close it explicitly after the transaction completes.
    with closing(sqlite3.connect(path)) as db, db:
        db.executescript("""
            create table nodes(id integer primary key, lat real, lon real);
            create table edges(src integer, dst integer, factor real);
            create index edges_src on edges(src);
            create index edges_factor on edges(factor);
            create virtual table node_spatial using rtree(id,min_lat,max_lat,min_lon,max_lon);
            create table metadata(key text primary key, value text);
        """)
        db.executemany("insert into nodes values(?,1,1)", [(i,) for i in range(count)])
        db.executemany("insert into edges values(?,?,1)", [(i, i+1) for i in range(count)])
        db.execute("insert into node_spatial select id,lat,lat,lon,lon from nodes")
        db.executemany("insert into metadata values(?,?)", [
            ("source_file", source), ("imported_utc", imported.isoformat()),
            ("nodes", str(count)), ("edges", str(count)),
        ])


class UpdateTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = pathlib.Path(self.temp.name)
        self.target = self.directory / "rail.sqlite"
        graph(self.target, dt.datetime(2026, 9, 22, tzinfo=UTC))
        self.old = self.target.read_bytes()
        self.args = argparse.Namespace(directory=self.directory, image="existing-image",
                                       url=osm.DEFAULT_URL, force=False, status=False,
                                       allow_source_change=False)
        self.disk = patch.object(osm.shutil, "disk_usage", return_value=SimpleNamespace(free=100*osm.GIB))
        self.disk.start()
        self.addCleanup(self.disk.stop)
        self.image = patch.object(osm, "check_image")
        self.image_check = self.image.start()
        self.addCleanup(self.image.stop)
        self.download = patch.object(osm, "download", side_effect=lambda url, target, reserve: target.write_bytes(b"fixture"))
        self.down = self.download.start()
        self.addCleanup(self.download.stop)
        self.importer = patch.object(osm, "import_graph", side_effect=lambda stage, source, image: graph(stage/"rail.sqlite", NOW, source.name))
        self.imp = self.importer.start()
        self.addCleanup(self.importer.stop)

    def test_calendar(self):
        self.assertEqual(osm.add_three_months(dt.datetime(2025, 11, 30, tzinfo=UTC)),
                         dt.datetime(2026, 2, 28, tzinfo=UTC))
        self.assertEqual(osm.add_three_months(dt.datetime(2023, 11, 30, tzinfo=UTC)),
                         dt.datetime(2024, 2, 29, tzinfo=UTC))
        self.assertEqual(osm.add_three_months(dt.datetime(2026, 12, 22, tzinfo=UTC)),
                         dt.datetime(2027, 3, 22, tzinfo=UTC))

    def test_corrupt_attempt_stamp(self):
        attempt = self.directory / ".rail-update-attempt"
        attempt.write_text("invalid")
        self.assertEqual(osm.last_attempt(attempt),
                         dt.datetime.fromtimestamp(attempt.stat().st_mtime, UTC))

    def test_low_disk_after_download_preserves_graph(self):
        with patch.object(osm.shutil, "disk_usage", side_effect=[
                SimpleNamespace(free=100*osm.GIB), SimpleNamespace(free=osm.GIB)]):
            self.down.side_effect = None
            with self.assertRaisesRegex(OSError, "after OSM download"):
                osm.update(self.args, NOW)
        self.imp.assert_not_called()
        self.assertEqual(self.target.read_bytes(), self.old)

    def test_import_process_stopped_on_low_disk(self):
        process = Mock()
        process.poll.return_value = None
        with patch.object(osm, "import_graph", wraps=import_graph_real):
            with patch.object(osm.subprocess, "Popen", return_value=process), \
                    patch.object(osm.subprocess, "run") as docker, \
                    patch.object(osm.shutil, "disk_usage", return_value=SimpleNamespace(free=0)):
                with self.assertRaisesRegex(OSError, "disk space reserve"):
                    osm.import_graph(self.directory, self.directory/"test.osm.pbf", "local")
                process.terminate.assert_called_once()
                self.assertEqual(docker.call_args.args[0][:3], ["docker", "rm", "-f"])

    def test_repair_requires_explicit_force(self):
        self.target.write_bytes(b"corrupt")
        with self.assertRaises(sqlite3.DatabaseError):
            osm.update(self.args, NOW)
        self.args.force = True
        self.args.repair_invalid_graph = True
        osm.update(self.args, NOW)
        self.assertEqual(osm.metadata(self.target)["imported_utc"], NOW.isoformat())

    def test_not_due(self):
        osm.update(self.args, NOW - dt.timedelta(days=1))
        self.down.assert_not_called()
        self.assertEqual(self.target.read_bytes(), self.old)

    def test_due_and_no_repeat(self):
        osm.update(self.args, NOW)
        self.imp.assert_called_once()
        self.assertEqual(osm.metadata(self.target)["imported_utc"], NOW.isoformat())
        osm.update(self.args, NOW + dt.timedelta(days=1))
        self.down.assert_called_once()
        self.assertEqual(list(self.directory.glob(".rail-update-*/*")), [])

    def test_initial_import(self):
        self.target.unlink()
        osm.update(self.args, NOW)
        self.imp.assert_called_once()
        self.assertEqual(osm.metadata(self.target)["imported_utc"], NOW.isoformat())
        self.assertEqual(list(self.directory.glob(".rail-update-*/*")), [])

    def test_status_read_only(self):
        self.args.status = True
        osm.update(self.args, NOW)
        self.down.assert_not_called()
        self.assertEqual([p.name for p in self.directory.iterdir()], ["rail.sqlite"])

    def test_failed_import_retry(self):
        self.imp.side_effect = ValueError("broken import")
        with self.assertRaises(ValueError):
            osm.update(self.args, NOW)
        self.assertEqual(self.target.read_bytes(), self.old)
        osm.update(self.args, NOW + dt.timedelta(days=1))
        self.down.assert_called_once()
        self.args.force = True
        with self.assertRaises(ValueError):
            osm.update(self.args, NOW + dt.timedelta(days=1))
        self.assertEqual(self.down.call_count, 2)

    def test_smaller_graph_refused(self):
        self.imp.side_effect = lambda stage, source, image: graph(stage/"rail.sqlite", NOW, source.name, 2)
        with self.assertRaisesRegex(ValueError, "unexpectedly fewer"):
            osm.update(self.args, NOW)
        self.assertEqual(self.target.read_bytes(), self.old)

    def test_source_change_refused(self):
        self.args.url = "https://download.geofabrik.de/europe/austria-latest.osm.pbf"
        with self.assertRaisesRegex(ValueError, "Source differs"):
            osm.update(self.args, NOW)
        self.down.assert_not_called()
        self.args.allow_source_change = True
        osm.update(self.args, NOW)
        self.assertEqual(osm.metadata(self.target)["source_file"], "austria-latest.osm.pbf")

    def test_parallel_update_skipped(self):
        with (self.directory/".rail-update.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            osm.update(self.args, NOW)
        self.down.assert_not_called()

    def test_concurrent_replacement_refused(self):
        def changed(stage, source, image):
            graph(stage/"rail.sqlite", NOW, source.name)
            self.target.unlink()
            graph(self.target, NOW, "manual-latest.osm.pbf")
        self.imp.side_effect = changed
        with self.assertRaisesRegex(ValueError, "changed during import"):
            osm.update(self.args, NOW)
        self.assertEqual(osm.metadata(self.target)["source_file"], "manual-latest.osm.pbf")

    def test_reader_keeps_old_graph_until_close(self):
        reader = sqlite3.connect(self.target.as_uri() + "?mode=ro", uri=True)
        self.addCleanup(reader.close)
        old_date = reader.execute("select value from metadata where key='imported_utc'").fetchone()[0]
        osm.update(self.args, NOW)
        self.assertEqual(reader.execute("select value from metadata where key='imported_utc'").fetchone()[0], old_date)
        self.assertEqual(osm.metadata(self.target)["imported_utc"], NOW.isoformat())

    def test_missing_image_does_not_download(self):
        self.image_check.side_effect = OSError("missing image")
        with self.assertRaises(OSError):
            osm.update(self.args, NOW)
        self.down.assert_not_called()
        self.assertEqual(self.target.read_bytes(), self.old)

    def test_bad_graph_refused(self):
        self.imp.side_effect = lambda stage, source, image: (stage/"rail.sqlite").write_bytes(b"not sqlite")
        with self.assertRaises(sqlite3.Error):
            osm.update(self.args, NOW)
        self.assertEqual(self.target.read_bytes(), self.old)


if __name__ == "__main__":
    unittest.main()
