"""Offline checks for the real report and deletion predicates.

The lock transaction is PostgreSQL-specific and is tested separately in the
integration suite. This test never connects to the configured app database.
"""
import json
from pathlib import Path
import sqlite3
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
SQL = json.loads(subprocess.check_output([
    "perl", "-Ilib", "-MTravelynx::Helper::PolylineCleanup", "-MJSON::PP",
    "-e", "print encode_json([Travelynx::Helper::PolylineCleanup::_report_sql(), "
          "Travelynx::Helper::PolylineCleanup::_prune_sql()])",
], cwd=ROOT, text=True))
REPORT, PRUNE = SQL


class PolylineCleanupTest(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.executescript("""
            pragma foreign_keys = on;
            create table polylines (id integer primary key, source text not null);
            create table journeys (
                id integer primary key, polyline_id integer references polylines(id),
                cancelled integer not null default 0
            );
            create table in_transit (
                user_id integer primary key, polyline_id integer references polylines(id)
            );
            insert into polylines values
                (1, 'osm'), (2, 'osm'), (3, 'osm'), (4, 'gpx'), (5, 'backend'),
                (6, 'osm'), (7, 'osm'), (8, 'osm'), (9, 'osm'), (10, 'future_source');
            insert into journeys values
                (1, 1, 0), (2, 1, 0), (3, null, 0), (4, 6, 1),
                (5, 7, 0), (6, 9, 0);
            insert into in_transit values (1, 2), (2, 7), (3, null);
        """)

    def report(self):
        return {source: (total, unused) for source, total, unused in self.db.execute(REPORT)}

    def ids(self):
        return [row[0] for row in self.db.execute("select id from polylines order by id")]

    def test_report_is_read_only_and_counts_shared_tracks_once(self):
        self.assertEqual(self.report(), {
            "backend": (1, 1), "future_source": (1, 1), "gpx": (1, 1), "osm": (7, 2),
        })
        self.assertEqual(self.ids(), list(range(1, 11)))

    def test_prune_preserves_all_referenced_and_non_osm_tracks(self):
        self.assertEqual(self.db.execute(PRUNE).rowcount, 2)
        self.assertEqual(self.ids(), [1, 2, 4, 5, 6, 7, 9, 10])
        self.assertEqual(self.db.execute("select count(*) from journeys").fetchone()[0], 6)
        self.assertEqual(self.db.execute("select count(*) from in_transit").fetchone()[0], 3)
        self.assertEqual(self.db.execute("pragma foreign_key_check").fetchall(), [])
        self.assertEqual(self.db.execute(PRUNE).rowcount, 0)
        self.assertEqual(self.report()["osm"], (5, 0))

    def test_rechecks_after_report(self):
        self.report()
        self.db.execute("update journeys set polyline_id=8 where id=6")
        self.assertEqual(self.db.execute(PRUNE).rowcount, 2)
        self.assertEqual(self.ids(), [1, 2, 4, 5, 6, 7, 8, 10])

    def test_empty_database(self):
        self.db.executescript("delete from journeys; delete from in_transit; delete from polylines;")
        self.assertEqual(self.report(), {})
        self.assertEqual(self.db.execute(PRUNE).rowcount, 0)


if __name__ == "__main__":
    unittest.main()
