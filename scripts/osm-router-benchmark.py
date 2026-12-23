#!/usr/bin/env python3
"""Compare Dijkstra and A* on the same read-only graph and stops JSON."""
import argparse
import importlib.util
import json
from pathlib import Path
import time

spec = importlib.util.spec_from_file_location('router', Path(__file__).with_name('osm-rail-router.py'))
router = importlib.util.module_from_spec(spec)
spec.loader.exec_module(router)
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('database')
parser.add_argument('request', help='JSON file with stops and optional profile')
args = parser.parse_args()
request = json.loads(Path(args.request).read_text())
for astar in (False, True):
    metrics = {}
    start = time.monotonic()
    result = router.route(args.database, request['stops'], request.get('profile', 'auto'), use_astar=astar, metrics=metrics)
    print(json.dumps({'mode': 'A* (if indexed)' if astar else 'Dijkstra', 'seconds': round(time.monotonic()-start, 3), **metrics, 'ok': result['ok'], 'reason': result.get('reason'), 'points': len(result.get('polyline', []))}))
