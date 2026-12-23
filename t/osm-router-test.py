"""Offline regression tests with a synthetic railway graph."""
import importlib.util
import pathlib
import random
import sqlite3
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location('router', pathlib.Path(__file__).resolve().parents[1] / 'scripts/osm-rail-router.py')
router = importlib.util.module_from_spec(spec)
spec.loader.exec_module(router)

class RouterTest(unittest.TestCase):
    def test_route(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / 'rail.sqlite'
            db = sqlite3.connect(path)
            db.executescript('CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL); CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL); CREATE TABLE metadata(key TEXT,value TEXT);')
            points = [(51.51, 7.46), (51.50, 7.35), (51.48, 7.22)]
            db.executemany('INSERT INTO nodes VALUES (?,?,?)', [(i, *p) for i,p in enumerate(points,1)])
            db.executemany('INSERT INTO edges VALUES (?,?,1)', [(1,2),(2,1),(2,3),(3,2)])
            db.commit()
            result = router.route(path, [list(p) for p in points])
            self.assertTrue(result['ok'], result)
            self.assertEqual(result['polyline'], points)
            self.assertEqual(result['stop_indices'], [0,1,2])
            reverse = router.route(path, [list(points[-1]), list(points[0])])
            self.assertEqual(reverse['polyline'], points[::-1])
            self.assertFalse(router.route(path, [[7.46,51.51],[7.22,51.48]])['ok'])
            self.assertFalse(router.route(path, [list(points[0])]*2)['ok'])
            self.assertIsNone(router.shortest_path(db,1,3,max_cost=10))
            db.close()

    def test_ridden_interval_fallback(self):
        points = [None, [52, 8], [52, 8.1], [52, 8.2], None]
        response = {"ok": True, "polyline": points[1:4], "stop_indices": [0, 1, 2]}
        with mock.patch.object(router, "route", return_value=response) as solve:
            result = router.route_for_ride("fixture", points, "rail", [1, 3])
            solve.assert_called_once_with("fixture", points[1:4], "rail")
            self.assertEqual(result["route_scope"], [1, 3])
            self.assertEqual(result["source_metadata"]["route_scope"], [1, 3])
        points[0], points[4] = [53, 8], [51, 8]
        failure = {"ok": False, "reason_code": "no_connection",
                   "reason": "Keine plausible Bahnverbindung zwischen Halt 1 und Halt 2 gefunden"}
        with mock.patch.object(router, "route", side_effect=[failure, dict(response)]) as solve:
            result = router.route_for_ride("fixture", points, "rail", [1, 3])
            self.assertEqual(solve.call_count, 2)
            self.assertEqual(result["route_scope"], [1, 3])
        with mock.patch.object(router, "route", return_value=dict(failure)) as solve:
            result = router.route_for_ride("fixture", points, "rail", [1, 3])
            self.assertIn("Halt 2 und Halt 3", result["reason"])
            self.assertEqual(solve.call_count, 2)
        with mock.patch.object(router, "route", return_value=dict(failure)) as solve:
            router.route_for_ride("fixture", points, "rail", [0, 4])
            self.assertEqual(solve.call_count, 1)
        with mock.patch.object(router, "route") as solve:
            points[2] = None
            self.assertFalse(router.route_for_ride("fixture", points, "rail", [1, 3])["ok"])
            solve.assert_not_called()

    def test_many_waypoints(self):
        # Exercise the unchanged router with more than three intermediate
        # stations, spaced apart so the expected snapped nodes are unique.
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / 'rail.sqlite'
            db = sqlite3.connect(path)
            db.executescript('CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL); CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL); CREATE TABLE metadata(key TEXT,value TEXT);')
            points = [(52, 8 + i * .05) for i in range(12)]
            db.executemany('INSERT INTO nodes VALUES (?,?,?)',
                           [(i, *point) for i, point in enumerate(points, 1)])
            edges = [(i, i + 1) for i in range(1, len(points))]
            db.executemany('INSERT INTO edges VALUES (?,?,1)', edges + [(b, a) for a, b in edges])
            db.commit()
            db.close()
            result = router.route(path, [list(point) for point in points])
            self.assertTrue(result['ok'], result)
            self.assertEqual(result['polyline'], points)
            self.assertEqual(result['stop_indices'], list(range(len(points))))

    def test_multiple_targets_and_weights(self):
        db = sqlite3.connect(':memory:')
        self.addCleanup(db.close)
        db.executescript('CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL); CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL);')
        db.executemany('INSERT INTO nodes VALUES (?,?,?)', [(1,52,8),(2,52,8.01),(3,52,8.02),(4,52.001,8.01)])
        db.executemany('INSERT INTO edges VALUES (?,?,?)', [(1,2,3),(2,3,3),(1,4,1),(4,3,1)])
        results = router.shortest_paths(db, 1, [2,3,99], 10000)
        self.assertEqual(set(results), {2,3})
        self.assertEqual(results[3][0], [(52,8),(52.001,8.01),(52,8.02)])
        self.assertEqual(router.shortest_paths(db,1,[3],10), {})

    def test_readonly_path_and_invalid_coordinates(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / 'rail ? #.sqlite'
            db = sqlite3.connect(path)
            db.executescript('CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL); CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL); CREATE TABLE metadata(key TEXT,value TEXT);')
            db.close()
            self.assertFalse(router.route(path, [[52,8],[53,9]])['ok'])
            for point in ([91,8], [52,181], [float('nan'),8]):
                with self.assertRaises(ValueError):
                    router.route(path, [point,[52,8]])

    def test_astar_spatial_profiles(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / 'rail.sqlite'
            db = sqlite3.connect(path)
            db.executescript("""CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL);
                CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL,railway TEXT);
                CREATE TABLE metadata(key TEXT,value TEXT);
                CREATE INDEX edges_factor ON edges(factor);
                CREATE INDEX edges_src ON edges(src);
                CREATE VIRTUAL TABLE node_spatial USING rtree(id,min_lat,max_lat,min_lon,max_lon);""")
            points = [(1,52,8),(2,52,8.01),(3,52,8.02),(4,52.001,8.01)]
            db.executemany('INSERT INTO nodes VALUES (?,?,?)', points)
            db.executemany('INSERT INTO edges VALUES (?,?,?,?)', [(1,2,.96,'rail'),(2,3,.96,'rail'),(1,4,1,'tram'),(4,3,1,'tram'),(3,2,.96,'rail'),(3,4,1,'tram')])
            db.execute('INSERT INTO node_spatial SELECT id,lat,lat,lon,lon FROM nodes')
            db.commit()
            self.assertEqual(router.nearest_nodes(db,(52,8)), router.nearest_nodes(db,(52,8),spatial=True))
            self.assertEqual(router.shortest_paths(db,1,[2,3],10000),router.shortest_paths(db,1,[2,3],10000,min_factor=.96))
            for profile, middle in [('rail',(52,8.01)),('tram',(52.001,8.01))]:
                result = router.route(path, [[52,8],[52,8.02]],profile)
                self.assertTrue(result['ok'],result)
                self.assertEqual(result['polyline'][1],middle)
                self.assertEqual(result['source_metadata']['effective_profile'],profile)
            self.assertFalse(router.route(path,[[52,8],[52,8.02]],'subway')['ok'])
            db.close()

    def disconnected_platform_graph(self, tmp):
        path = pathlib.Path(tmp) / 'rail.sqlite'
        db = sqlite3.connect(path)
        db.executescript("""CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL);
            CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL);
            CREATE TABLE metadata(key TEXT,value TEXT);
            CREATE INDEX edges_src ON edges(src);
            CREATE INDEX nodes_latlon ON nodes(lat,lon);
            CREATE INDEX edges_factor ON edges(factor);
            CREATE VIRTUAL TABLE node_spatial USING rtree(id,min_lat,max_lat,min_lon,max_lon);""")
        points = [(i+1, 52, 8+i*.005) for i in range(101)]
        edges = [(i, i+1) for i in range(1,101)]
        for i in range(7):
            points += [(200+i,52+(i+1)*.0001,8), (300+i,52+(i+1)*.0001,8.5)]
            edges.append((1,200+i))
            if i:
                edges.append((299+i,300+i))
        # Branch extends beyond destination but remains inside the old
        # search radius. Old searches visit it for each start candidate.
        points.extend((1000+i,52,8.505+i*.0001) for i in range(4000))
        edges.extend([(101,1000), *((i,i+1) for i in range(1000,4999))])
        db.executemany('INSERT INTO nodes VALUES (?,?,?)',points)
        db.executemany('INSERT INTO edges VALUES (?,?,1)',edges+[(b,a) for a,b in edges])
        db.execute('INSERT INTO node_spatial SELECT id,lat,lat,lon,lon FROM nodes')
        db.commit()
        db.close()
        return path

    def test_final_leg_with_disconnected_station_candidates(self):
        # The previously fixed two-stop case must not regress.
        with tempfile.TemporaryDirectory() as tmp:
            path = self.disconnected_platform_graph(tmp)
            request = [[52,8],[52,8.5]]
            for use_astar in (False, True):
                old_metrics, new_metrics = {}, {}
                with mock.patch.object(router, 'best_final_path', return_value=None):
                    baseline = router.route(path,request,use_astar=use_astar,metrics=old_metrics)
                result = router.route(path,request,use_astar=use_astar,metrics=new_metrics)
                self.assertTrue(result['ok'],result)
                self.assertEqual(result['polyline'],baseline['polyline'])
                self.assertEqual(result['stop_indices'],baseline['stop_indices'])
                self.assertLess(new_metrics['expanded'] * 10,old_metrics['expanded'])
                print(f"Disconnected platform benchmark A*={use_astar}: "
                      f"{old_metrics['expanded']} -> {new_metrics['expanded']} expansions")

    def test_whole_route_with_disconnected_intermediate_candidates(self):
        # Same problematic station, now in the middle of a six-stop ride.
        # Compare against v5's per-leg solver, not a greedily joined route.
        with tempfile.TemporaryDirectory() as tmp:
            path = self.disconnected_platform_graph(tmp)
            request = [[52,8],[52,8.5],[52,8.55],[52,8.6],[52,8.65],[52,8.7]]
            for use_astar in (False, True):
                old_metrics, new_metrics = {}, {}
                with mock.patch.object(router, 'best_route_path', return_value=None):
                    baseline = router.route(path, request, use_astar=use_astar, metrics=old_metrics)
                result = router.route(path, request, use_astar=use_astar, metrics=new_metrics)
                self.assertTrue(baseline['ok'], baseline)
                self.assertTrue(result['ok'], result)
                self.assertEqual(new_metrics['global_search'], 'accepted')
                self.assertEqual(result['polyline'], baseline['polyline'])
                self.assertEqual(result['stop_indices'], baseline['stop_indices'])
                self.assertEqual(result['snapped_stops'], 6)
                self.assertLess(new_metrics['expanded'] * (10 if use_astar else 3),
                                old_metrics['expanded'])
                print(f"Six-stop benchmark A*={use_astar}: "
                      f"{old_metrics['expanded']} -> {new_metrics['expanded']} expansions")

    def make_graph(self, tmp, points, edges):
        path = pathlib.Path(tmp) / 'rail.sqlite'
        db = sqlite3.connect(path)
        db.executescript("""CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL);
            CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL,railway TEXT);
            CREATE TABLE metadata(key TEXT,value TEXT);
            CREATE INDEX edges_factor ON edges(factor);
            CREATE INDEX edges_src ON edges(src);
            CREATE VIRTUAL TABLE node_spatial USING rtree(id,min_lat,max_lat,min_lon,max_lon);""")
        db.executemany('INSERT INTO nodes VALUES (?,?,?)', points)
        db.executemany("INSERT INTO edges VALUES (?,?,?,?)", edges)
        db.execute('INSERT INTO node_spatial SELECT id,lat,lat,lon,lon FROM nodes')
        db.commit()
        db.close()
        return path

    def test_whole_route_keeps_reachable_platform(self):
        # The cheapest first leg ends on a disconnected platform. Only the
        # more distant parallel track supports the entire ride.
        with tempfile.TemporaryDirectory() as tmp:
            points = [(1,52,8),(2,52,8.1),(3,52.0005,8),
                      (4,52.0005,8.1),(5,52.0005,8.2)]
            pairs = [(1,2),(3,4),(4,5)]
            edges = [(a,b,1,'rail') for a,b in pairs + [(b,a) for a,b in pairs]]
            path = self.make_graph(tmp, points, edges)
            metrics = {}
            stops = [[52,8],[52,8.1],[52,8.2]]
            with mock.patch.object(router, 'best_route_path', return_value=None):
                baseline = router.route(path, stops, 'rail')
            result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertTrue(result['ok'], result)
            self.assertEqual(result['polyline'], [(52.0005,8),(52.0005,8.1),(52.0005,8.2)])
            self.assertEqual(result['polyline'], baseline['polyline'])
            self.assertEqual(metrics['global_search'], 'accepted')
            self.assertEqual(result['stop_indices'], [0,1,2])
            reverse = router.route(path, stops[::-1], 'rail')
            self.assertEqual(reverse['polyline'], result['polyline'][::-1])

    def crowded_station_graph(self, tmp, *, outer_lat=52.0015, continuous=True,
                              through_class='rail'):
        # The eight closest nodes at B are on two disconnected track groups:
        # some can be reached from A, others lead to C. A ninth, slightly
        # more distant node connects a different pair of platforms at A/C.
        points = [(1,52,8),(2,52.0005,8),(3,52,8.2),(4,52.0005,8.2)]
        points += [(10+i,52+i*.00005,8.1) for i in range(8)]
        points.append((18,outer_lat,8.1))
        pairs = [(1,i,1,'rail') for i in range(10,14)]
        pairs += [(i,3,1,'rail') for i in range(14,18)]
        pairs.append((2,18,1,through_class))
        if continuous:
            pairs.append((18,4,1,through_class))
        edges = pairs + [(b,a,f,c) for a,b,f,c in pairs]
        return self.make_graph(tmp, points, edges)

    def test_adaptive_candidates_connect_crowded_intermediate_station(self):
        stops = [[52,8],[52,8.1],[52,8.2]]
        with tempfile.TemporaryDirectory() as tmp:
            path = self.crowded_station_graph(tmp)
            # Verify the original failure: each section is routable alone
            # with eight candidates, but there is no continuous journey.
            with mock.patch.object(router, 'RETRY_SNAP_CANDIDATE_LIMIT', 8):
                for pair in (stops[:2], stops[1:]):
                    result = router.route(path, pair, 'rail')
                    self.assertTrue(result['ok'], result)
                    self.assertEqual(result['source_metadata']['snap_candidate_limit'], 8)
                result = router.route(path, stops, 'rail')
                self.assertFalse(result['ok'], result)
                self.assertEqual(result['reason_code'], 'no_connection')

            for use_astar in (False, True):
                for profile in ('auto', 'rail'):
                    with self.subTest(use_astar=use_astar, profile=profile):
                        metrics = {}
                        result = router.route(path, stops, profile,
                                              use_astar=use_astar, metrics=metrics)
                        self.assertTrue(result['ok'], result)
                        self.assertEqual(metrics['candidate_attempts'], [8,24])
                        self.assertEqual(result['source_metadata']['snap_candidate_limit'], 24)
                        self.assertEqual(result['polyline'],
                                         [(52.0005,8),(52.0015,8.1),(52.0005,8.2)])
                        self.assertEqual(result['stop_indices'], [0,1,2])
                        self.assertEqual(result['source_metadata']['effective_profile'], profile)
            # A failure detected in the per-leg fallback must also retry.
            metrics = {}
            with mock.patch.object(router, 'best_route_path', return_value=None):
                result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertTrue(result['ok'], result)
            self.assertEqual(metrics['candidate_attempts'], [8,24])
            self.assertEqual(result['stop_indices'], [0,1,2])

    def test_adaptive_candidates_do_not_retry_successful_routes(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = self.crowded_station_graph(tmp)
            metrics = {}
            with mock.patch.object(router, 'route_with_candidates',
                                   wraps=router.route_with_candidates) as solve:
                result = router.route(path, [[52,8],[52,8.1]], 'rail', metrics=metrics)
            self.assertTrue(result['ok'], result)
            self.assertEqual(solve.call_count, 1)
            self.assertEqual(metrics['candidate_attempts'], [8])
            self.assertEqual(result['source_metadata']['snap_candidate_limit'], 8)

    def test_adaptive_candidates_stop_after_one_unsuccessful_retry(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = self.crowded_station_graph(tmp, continuous=False)
            metrics = {}
            result = router.route(path, [[52,8],[52,8.1],[52,8.2]], 'rail', metrics=metrics)
            self.assertFalse(result['ok'], result)
            self.assertEqual(metrics['candidate_attempts'], [8,24])
            self.assertNotIn('polyline', result)
            self.assertIn('24 Gleiskandidaten', result['reason'])

    def test_adaptive_candidates_respect_radius_and_profile(self):
        stops = [[52,8],[52,8.1],[52,8.2]]
        with tempfile.TemporaryDirectory() as tmp:
            path = self.crowded_station_graph(tmp, outer_lat=52.004)
            metrics = {}
            result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertFalse(result['ok'], result)
            self.assertEqual(metrics['candidate_attempts'], [8])
        with tempfile.TemporaryDirectory() as tmp:
            path = self.crowded_station_graph(tmp, through_class='tram')
            metrics = {}
            result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertFalse(result['ok'], result)
            self.assertEqual(metrics['candidate_attempts'], [8])
            result = router.route(path, stops, 'auto', metrics=metrics)
            self.assertTrue(result['ok'], result)
            self.assertEqual(metrics['candidate_attempts'], [8,24])

    def test_whole_route_profile_and_unreachable(self):
        # The only complete path uses tram edges; a strict rail search must
        # prove failure instead of switching transport profiles or rerunning
        # all candidates.
        with tempfile.TemporaryDirectory() as tmp:
            points = [(1,52,8),(2,52,8.1),(3,52,8.2),(4,52.01,8.1)]
            pairs = [(1,2,1,'rail'),(2,4,1,'rail'),(2,3,1,'tram')]
            edges = pairs + [(b,a,f,c) for a,b,f,c in pairs]
            # Provide a separate rail candidate at the third stop.
            points.extend([(5,52.0005,8.2),(6,52.0005,8.21)])
            edges.extend([(5,6,1,'rail'),(6,5,1,'rail')])
            path = self.make_graph(tmp, points, edges)
            stops = [[52,8],[52,8.1],[52,8.2]]
            metrics = {}
            with mock.patch.object(router, 'shortest_paths', side_effect=AssertionError('redundant fallback')):
                result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertFalse(result['ok'])
            self.assertEqual(metrics['global_search'], 'unreachable')
            result = router.route(path, stops, 'auto')
            self.assertTrue(result['ok'], result)
            self.assertEqual(result['polyline'], [(52,8),(52,8.1),(52,8.2)])

    def test_whole_route_repeated_stop_and_working_set_limit(self):
        with tempfile.TemporaryDirectory() as tmp:
            points = [(1,52,8),(2,52,8.0001),(3,52,8.1)]
            pairs = [(1,2),(2,3)]
            edges = [(a,b,1,'rail') for a,b in pairs + [(b,a) for a,b in pairs]]
            path = self.make_graph(tmp, points, edges)
            stops = [[52,8],[52,8],[52,8.1]]
            with mock.patch.object(router, 'best_route_path', return_value=None):
                baseline = router.route(path, stops, 'rail')
            metrics = {}
            result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertTrue(baseline['ok'], baseline)
            self.assertEqual(metrics['global_search'], 'fallback')
            self.assertEqual(result['polyline'], baseline['polyline'])
            self.assertEqual(result['stop_indices'], baseline['stop_indices'])
            self.assertTrue(all(b>a for a,b in zip(result['stop_indices'], result['stop_indices'][1:])))

            ordinary = [[52,8],[52,8.0001],[52,8.1]]
            normal = router.route(path, ordinary, 'rail', metrics=metrics)
            self.assertEqual(metrics['global_search'], 'accepted')
            with mock.patch.object(router, 'GLOBAL_STATE_LIMIT', 1):
                limited = router.route(path, ordinary, 'rail', metrics=metrics)
            self.assertEqual(limited['polyline'], normal['polyline'])
            self.assertEqual(limited['stop_indices'], normal['stop_indices'])
            self.assertEqual(metrics['global_search'], 'fallback')

    def test_whole_route_leg_length_validation(self):
        with tempfile.TemporaryDirectory() as tmp:
            points = [(1,52,8),(2,52,8.01),(3,52,8.02),(4,52.0004,8)]
            points.extend((10+i,52+(.005 if i%2 else -.005),8.0005+i*.0004)
                          for i in range(20))
            # Slow but valid alternate start versus a cheap, long zigzag
            # from the nearest start candidate. All points stay in the
            # geometric corridor but the total leg length is excessive.
            zigzag = [1] + list(range(10,30)) + [2]
            edges = [(a,b,.01,'rail') for a,b in zip(zigzag,zigzag[1:])]
            edges += [(4,2,1,'rail'),(2,3,1,'rail'),(3,2,1,'rail')]
            path = self.make_graph(tmp, points, edges)
            stops = [[52,8],[52,8.01],[52,8.02]]
            with mock.patch.object(router, 'best_route_path', return_value=None):
                baseline = router.route(path, stops, 'rail')
            result_metrics = {}
            result = router.route(path, stops, 'rail', metrics=result_metrics)
            self.assertTrue(baseline['ok'], baseline)
            self.assertEqual(result_metrics['global_search'], 'fallback')
            self.assertEqual(result['polyline'], baseline['polyline'])
            self.assertEqual(result['polyline'], [(52.0004,8),(52,8.01),(52,8.02)])

    def test_whole_route_leg_weighted_cost_validation(self):
        # The globally cheapest relaxed ride exceeds the first leg's
        # weighted cost limit. The alternative stays within both limits.
        with tempfile.TemporaryDirectory() as tmp:
            points = [(1,52,8),(2,52,8.01),(3,52,8.02),
                      (4,52.0005,8),(5,52.0005,8.01),(6,52.0005,8.02)]
            pairs = [(1,2,80,'rail'),(2,3,1,'rail'),
                     (4,5,45,'rail'),(5,6,45,'rail')]
            path = self.make_graph(tmp, points, pairs + [(b,a,f,c) for a,b,f,c in pairs])
            stops = [[52,8],[52,8.01],[52,8.02]]
            metrics = {}
            result = router.route(path, stops, 'rail', metrics=metrics)
            self.assertTrue(result['ok'], result)
            self.assertEqual(metrics['global_search'], 'fallback')
            self.assertEqual(result['polyline'], [(52.0005,8),(52.0005,8.01),(52.0005,8.02)])

    def test_whole_route_weighted_graphs_match_per_leg_solver(self):
        # Reproducible branching tracks, weights and repeated station visits.
        # This catches wrong candidate dominance and backtracking decisions.
        for seed in range(20):
            with self.subTest(seed=seed), tempfile.TemporaryDirectory() as tmp:
                rng = random.Random(seed)
                points = [(x*3+y+1, 52+y*.0007, 8+x*.01)
                          for x in range(10) for y in range(3)]
                pairs = []
                for x in range(9):
                    for y in range(3):
                        for z in range(3):
                            if y == z or rng.random() < .25:
                                pairs.append((x*3+y+1, (x+1)*3+z+1,
                                              .96+rng.random(), 'rail'))
                path = self.make_graph(tmp, points, pairs + [(b,a,f,c) for a,b,f,c in pairs])
                stops = [[52,8+x*.01] for x in (0,3,6,9,3,5)]
                with mock.patch.object(router, 'best_route_path', return_value=None):
                    baseline = router.route(path, stops, 'rail')
                result = router.route(path, stops, 'rail')
                self.assertTrue(baseline['ok'], baseline)
                self.assertEqual(result['polyline'], baseline['polyline'])
                self.assertEqual(result['stop_indices'], baseline['stop_indices'])

    def test_progress_identifies_search_and_leg(self):
        for stage, leg in (('whole-route', 3), ('per-leg', 2)):
            with mock.patch.object(router, 'log') as log:
                metrics = {'expanded': 49999, 'log_progress': True, 'stage': stage, 'legs': 5}
                router.record_expansion(metrics, leg)
                log.assert_called_once_with(f'OSM search ({stage}, leg {leg}/5): 50000 expanded nodes')

    def test_final_leg_falls_back_when_cheapest_path_is_invalid(self):
        # A coincident start/goal node wins the unconstrained search but
        # cannot represent a real ride. The previous candidate solver can
        # still find a nonempty route between the other nodes.
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / 'rail.sqlite'
            db = sqlite3.connect(path)
            db.executescript('CREATE TABLE nodes(id INTEGER PRIMARY KEY,lat REAL,lon REAL); CREATE TABLE edges(src INTEGER,dst INTEGER,factor REAL); CREATE TABLE metadata(key TEXT,value TEXT);')
            db.executemany('INSERT INTO nodes VALUES (?,?,?)', [(1,52,8),(2,52,8.0001)])
            db.executemany('INSERT INTO edges VALUES (?,?,1)', [(1,2),(2,1)])
            db.commit(); db.close()
            request = [[52,8],[52,8]]
            with mock.patch.object(router, 'best_final_path', return_value=None):
                baseline = router.route(path,request)
            result = router.route(path,request)
            self.assertTrue(result['ok'],result)
            self.assertEqual(result['polyline'],baseline['polyline'])

    def test_disabled_heuristic_does_not_compute_distances(self):
        db = sqlite3.connect(':memory:')
        self.addCleanup(db.close)
        with mock.patch.object(router, 'haversine', side_effect=AssertionError('unused heuristic')):
            self.assertEqual(router.goal_heuristic(db,[1,2],0)((52,8)),0)

if __name__ == '__main__':
    unittest.main()
