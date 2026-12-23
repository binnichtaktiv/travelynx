#!/usr/bin/env python3
"""Build and query a local OSM railway graph for Travelynx.

Usage:
  osm-rail-router.py import map.osm.pbf /var/lib/travelynx/rail.sqlite
  echo '{"stops":[[lat,lon],...]}' | osm-rail-router.py route /var/lib/travelynx/rail.sqlite

The importer first uses osmium-tool to create a railway-only PBF containing
railway ways and their referenced nodes. PyOsmium's location index is then
built only for this reduced file, not for the complete country extract.
"""
import heapq
import json
import math
import os
import shutil
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

RAIL_CLASSES = ("rail", "light_rail", "subway", "tram", "narrow_gauge")
EXCLUDED = {"abandoned", "disused", "construction", "proposed", "razed", "dismantled"}
NODE_BATCH_SIZE = 50_000
EDGE_BATCH_SIZE = 100_000
COMMIT_EVERY = 250_000
IMPORTER_VERSION = "3"
ROUTER_VERSION = "8"
# Keep the normal search small. Busy stations can have several unconnected
# tracks among the nearest nodes; retry a proven miss with more candidates
# within the same 300 m station radius and the same railway profile.
SNAP_CANDIDATE_LIMIT = 8
RETRY_SNAP_CANDIDATE_LIMIT = 24
# The whole-route search keeps several legs in memory at once. Fall back
# to the bounded per-leg solver if its working set grows too large.
GLOBAL_STATE_LIMIT = 250_000
PROFILES = {"rail": ("rail", "narrow_gauge"), "tram": ("tram", "light_rail"),
            "subway": ("subway", "light_rail"), "auto": RAIL_CLASSES}


def log(message):
    print(message, file=sys.stderr, flush=True)


def human_count(value):
    return f"{value:,}"


def haversine(a, b):
    lat1, lon1 = map(math.radians, a)
    lat2, lon2 = map(math.radians, b)
    dlat, dlon = lat2 - lat1, lon2 - lon1
    h = math.sin(dlat / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin(dlon / 2) ** 2
    return 6371000.0 * 2 * math.asin(math.sqrt(min(1.0, max(0.0, h))))


def connect(path):
    db = sqlite3.connect(path)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=NORMAL")
    db.execute("PRAGMA temp_store=FILE")
    db.execute("PRAGMA cache_size=-65536")  # 64 MiB SQLite page cache
    return db


class RailGraphBuilder:
    def __init__(self, db):
        self.db = db
        self.node_batch = []
        self.edge_batch = []
        self.pending_rows = 0
        self.nodes_seen = 0
        self.edge_rows_seen = 0
        self.ways_seen = 0
        self.ways_kept = 0

    def way(self, way):
        self.ways_seen += 1
        tags = way.tags
        railway = tags.get("railway")
        if railway not in RAIL_CLASSES or railway in EXCLUDED:
            return
        if any(
            tags.get(key) not in (None, "", "no", "false", "0")
            for key in ("disused", "abandoned", "razed", "proposed", "construction")
        ):
            return
        if tags.get("service") in {"yard", "siding", "spur", "crossover"}:
            return

        # Locations are attached by PyOsmium's location index. Because the
        # input has already been filtered, that index contains rail nodes only.
        refs = []
        for node in way.nodes:
            if not node.location.valid():
                return
            refs.append((node.ref, node.location.lat, node.location.lon))
        if len(refs) < 2:
            return

        self.ways_kept += 1
        self.node_batch.extend(refs)
        factor = {
            "rail": 1.0,
            "light_rail": 1.5,
            "subway": 1.4,
            "tram": 2.5,
            "narrow_gauge": 1.3,
        }[railway]
        if tags.get("usage") == "main":
            factor *= 0.96
        if tags.get("service"):
            factor *= 1.8
        for (a, _, _), (b, _, _) in zip(refs, refs[1:]):
            if a != b:
                self.edge_batch.append((a, b, factor, railway))
                self.edge_batch.append((b, a, factor, railway))

        self.nodes_seen += len(refs)
        self.edge_rows_seen += max(0, (len(refs) - 1) * 2)
        if len(self.node_batch) >= NODE_BATCH_SIZE or len(self.edge_batch) >= EDGE_BATCH_SIZE:
            self.flush()

    def flush(self, force_commit=False):
        node_count = len(self.node_batch)
        edge_count = len(self.edge_batch)
        if node_count:
            # A node can be shared by several railway ways. Keep its first
            # coordinate; OSM node coordinates are identical across ways.
            self.db.executemany(
                "INSERT OR IGNORE INTO nodes(id,lat,lon) VALUES (?,?,?)",
                self.node_batch,
            )
            self.node_batch.clear()
        if edge_count:
            self.db.executemany(
                "INSERT INTO edges(src,dst,factor,railway) VALUES (?,?,?,?)",
                self.edge_batch,
            )
            self.edge_batch.clear()
        self.pending_rows += node_count + edge_count
        if force_commit or self.pending_rows >= COMMIT_EVERY:
            self.db.commit()
            self.pending_rows = 0


def filter_railways(source, filtered):
    osmium = shutil.which("osmium")
    if not osmium:
        raise RuntimeError("osmium-tool is missing. Install the osmium-tool package in the Docker image and rebuild it.")

    if os.path.exists(filtered):
        os.remove(filtered)
    expressions = [f"w/railway={railway}" for railway in RAIL_CLASSES]
    command = [osmium, "tags-filter", "--progress", "-o", filtered, source, *expressions]
    log("[1/3] Filtering OSM data to railway ways and referenced nodes ...")
    log("      Command: " + " ".join(command))
    started = time.monotonic()
    subprocess.run(command, check=True)
    if not os.path.isfile(filtered) or os.path.getsize(filtered) == 0:
        raise RuntimeError("osmium tags-filter did not produce a valid filtered PBF file")
    log(
        f"[1/3] Filtering complete: {os.path.getsize(filtered) / (1024**2):.1f} MiB, "
        f"Elapsed {time.monotonic() - started:.1f} s"
    )


def import_pbf(pbf, target):
    import osmium

    pbf = os.path.abspath(pbf)
    target = os.path.abspath(target)
    if not os.path.isfile(pbf):
        raise FileNotFoundError(f"PBF file not found: {pbf}")
    os.makedirs(os.path.dirname(target), exist_ok=True)

    temporary = target + ".tmp"
    filtered = target + ".rail-only.osm.pbf"
    location_cache = target + ".node-locations"
    for candidate in (temporary, temporary + "-wal", temporary + "-shm", filtered, location_cache):
        if os.path.exists(candidate):
            os.remove(candidate)

    started = time.monotonic()
    db = None
    success = False
    try:
        filter_railways(pbf, filtered)

        log("[2/3] Building the SQLite railway graph from the filtered PBF file ...")
        db = connect(temporary)
        db.executescript("""
            CREATE TABLE nodes(id INTEGER PRIMARY KEY, lat REAL NOT NULL, lon REAL NOT NULL);
            CREATE TABLE edges(src INTEGER NOT NULL, dst INTEGER NOT NULL, factor REAL NOT NULL, railway TEXT NOT NULL);
            CREATE TABLE metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        """)
        builder = RailGraphBuilder(db)

        class ImportHandler(osmium.SimpleHandler):
            def __init__(self, graph_builder):
                super().__init__()
                self.graph_builder = graph_builder
                self.node_objects = 0
                self.way_objects = 0
                self.last_report = time.monotonic()

            def report(self):
                now = time.monotonic()
                total = self.node_objects + self.way_objects
                if total and (total % 100_000 == 0 or now - self.last_report >= 30):
                    log(
                        "      read: " + human_count(total)
                        + " objects (" + human_count(self.node_objects) + " nodes, "
                        + human_count(self.way_objects) + " ways); matching ways: "
                        + human_count(self.graph_builder.ways_kept)
                        + f"; elapsed: {now - started:.0f} s"
                    )
                    self.last_report = now

            def node(self, node):
                self.node_objects += 1
                self.report()

            def way(self, way):
                self.way_objects += 1
                self.graph_builder.way(way)
                self.report()

        # Disk-backed location storage is intentional: the railway-only file
        # is much smaller than the country PBF, and disk storage keeps the RAM
        # use bounded even when the railway node count is unexpectedly large.
        handler = ImportHandler(builder)
        handler.apply_file(
            filtered,
            locations=True,
            idx=f"sparse_file_array,{location_cache}",
        )

        builder.flush(force_commit=True)
        log(
            "      Import data written: " + human_count(builder.ways_kept)
            + " railway ways, " + human_count(builder.nodes_seen)
            + " node references, " + human_count(builder.edge_rows_seen)
            + " directed edges"
        )

        log("[3/3] Creating SQLite indexes and checking the database ...")
        db.execute("CREATE INDEX nodes_latlon ON nodes(lat, lon)")
        db.execute("CREATE INDEX edges_src ON edges(src)")
        db.execute("CREATE INDEX edges_factor ON edges(factor)")
        db.execute("CREATE VIRTUAL TABLE node_spatial USING rtree(id,min_lat,max_lat,min_lon,max_lon)")
        db.execute("INSERT INTO node_spatial SELECT id,lat,lat,lon,lon FROM nodes")
        db.execute("ANALYZE")
        node_count = db.execute("SELECT COUNT(*) FROM nodes").fetchone()[0]
        edge_count = db.execute("SELECT COUNT(*) FROM edges").fetchone()[0]
        if node_count == 0 or edge_count == 0:
            raise RuntimeError("Import produced no usable rail nodes or connections")

        metadata = {
            "source_file": os.path.basename(pbf),
            "source": "OpenStreetMap",
            "importer_version": IMPORTER_VERSION,
            "imported_utc": db.execute("SELECT strftime('%Y-%m-%dT%H:%M:%SZ','now')").fetchone()[0],
            "nodes": str(node_count),
            "edges": str(edge_count),
            "railway_ways": str(builder.ways_kept),
            "filter": ",".join(RAIL_CLASSES),
        }
        db.executemany("INSERT INTO metadata(key,value) VALUES (?,?)", metadata.items())
        db.commit()
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        db.execute("PRAGMA journal_mode=DELETE")
        db.close()
        db = None

        # Publish only a fully built database. Existing rail.sqlite stays
        # untouched if filtering, parsing, indexing or validation fails.
        os.replace(temporary, target)
        success = True
        log(
            "Import successful: " + human_count(node_count) + " nodes, "
            + human_count(edge_count) + " edges, "
            + f"Database {os.path.getsize(target) / (1024**2):.1f} MiB, "
            + f"Total elapsed {time.monotonic() - started:.1f} s"
        )
    finally:
        if db is not None:
            db.close()
        for candidate in (filtered, location_cache):
            if os.path.exists(candidate):
                os.remove(candidate)
        if not success:
            for candidate in (temporary, temporary + "-wal", temporary + "-shm"):
                if os.path.exists(candidate):
                    os.remove(candidate)

def nearest_nodes(db, coord, max_distance=300, limit=SNAP_CANDIDATE_LIMIT, classes=None, spatial=False):
    lat, lon = coord
    dlat = max_distance / 110540.0
    dlon = max_distance / max(
        1000.0, 111320.0 * math.cos(math.radians(lat))
    )

    bounds = (lat - dlat, lat + dlat, lon - dlon, lon + dlon)
    source = "nodes"
    condition = "lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?"
    if spatial:
        source = "node_spatial r CROSS JOIN nodes ON nodes.id=r.id"
        condition = "r.max_lat >= ? AND r.min_lat <= ? AND r.max_lon >= ? AND r.min_lon <= ?"
    edge_filter = ""
    if classes:
        edge_filter = " AND railway IN (" + ",".join("?" for _ in classes) + ")"
    rows = db.execute(
        f"SELECT nodes.id,lat,lon FROM {source} WHERE {condition} "
        f"AND EXISTS (SELECT 1 FROM edges WHERE src=nodes.id{edge_filter})",
        (*bounds, *(classes or ())),
    ).fetchall()

    ranked = sorted(
        (
            haversine(coord, (row[1], row[2])),
            row[0],
        )
        for row in rows
    )

    return [item for item in ranked if item[0] <= max_distance][:limit]


def outgoing_sql(classes):
    # The source index must drive the lookup, rather than a scan of nodes.
    sql = "SELECT e.dst,e.factor,n.lat,n.lon FROM edges e CROSS JOIN nodes n ON n.id=e.dst WHERE e.src=?"
    if classes:
        sql += " AND e.railway IN (" + ",".join("?" for _ in classes) + ")"
    return sql


def goal_heuristic(db, goals, min_factor):
    if not min_factor or not goals:
        return lambda coord: 0.0
    points = [row for goal in goals for row in db.execute(
        "SELECT lat,lon FROM nodes WHERE id=?", (goal,))]
    if not points:
        return lambda coord: 0.0
    # All candidates are close to one station. One distance evaluation per
    # node is enough: triangle inequality gives a lower bound to every goal.
    anchor = points[0]
    radius = max(haversine(anchor, p) for p in points)
    return lambda coord: min_factor * max(0.0, haversine(coord, anchor) - radius)


def record_expansion(metrics, leg=None):
    if metrics is not None:
        metrics["expanded"] = metrics.get("expanded", 0) + 1
        if metrics.get("log_progress") and metrics["expanded"] % 50000 == 0:
            context = metrics.get("stage", "search")
            leg = leg if leg is not None else metrics.get("leg")
            if leg is not None:
                context += f", leg {leg}/{metrics.get('legs', '?')}"
            log(f"OSM search ({context}): {metrics['expanded']} expanded nodes")


def shortest_paths(db, start, goals, max_cost, *, min_factor=0, classes=None, metrics=None):
    """Bounded multi-target A*; zero heuristic gives Dijkstra."""
    remaining = set(goals)
    best = {start: 0.0}
    prev = {}
    coords = {}
    heuristic = goal_heuristic(db, remaining, min_factor)
    edge_sql = outgoing_sql(classes)
    queue = []
    results = {}
    row = db.execute("SELECT lat,lon FROM nodes WHERE id=?", (start,)).fetchone()
    if row is None:
        return results
    coords[start] = row
    heapq.heappush(queue, (heuristic(row), 0.0, start))
    while queue and remaining:
        estimate, cost, node = heapq.heappop(queue)
        if estimate > max_cost:
            break
        if cost != best[node]:
            continue
        record_expansion(metrics)
        if node in remaining:
            remaining.remove(node)
            path = [coords[node]]
            cursor = node
            while cursor != start:
                cursor = prev[cursor]
                path.append(coords[cursor])
            results[node] = (path[::-1], cost)
            if not remaining:
                break
        for nxt, factor, lat, lon in db.execute(
            edge_sql, (node, *(classes or ()))
        ):
            if not math.isfinite(factor) or factor <= 0:
                raise ValueError("Invalid railway edge weight")
            coords[nxt] = (lat, lon)
            new_cost = cost + haversine(coords[node], coords[nxt]) * factor
            if new_cost <= max_cost and new_cost < best.get(nxt, math.inf):
                best[nxt] = new_cost
                prev[nxt] = node
                estimate = new_cost + heuristic(coords[nxt])
                if estimate <= max_cost:
                    heapq.heappush(queue, (estimate, new_cost, nxt))
    return results


def shortest_path(db, start, goal, max_cost=1500000):
    result = shortest_paths(db, start, [goal], max_cost).get(goal)
    return result[0] if result else None


def best_final_path(db, starts, scores, goals, max_length, max_cost, *,
                    min_factor=0, classes=None, metrics=None, snap_penalty=3.0):
    """Find the minimum total score, without requiring every goal to be reached.

    This is A* from a virtual source (initial scores) to a virtual sink
    (destination snap penalties). If the unconstrained optimum violates the
    existing per-leg constraints, return None and let the exact per-pair
    fallback handle the constraints. Only the last leg needs a single winner.
    """
    penalties = {node: distance * snap_penalty for distance, node in goals}
    if not penalties:
        return None
    heuristic = goal_heuristic(db, penalties, min_factor)
    min_penalty = min(penalties.values())
    edge_sql = outgoing_sql(classes)
    best, prev, coords, origins = {}, {}, {}, {}
    queue = []
    finite_scores = [score for score in scores if math.isfinite(score)]
    if not finite_scores:
        return None
    # Every feasible candidate has a total score no greater than this bound.
    bound = max(finite_scores) + max_cost + max(penalties.values())
    winner = None
    for i, (_, node) in enumerate(starts):
        score = scores[i]
        if not math.isfinite(score) or score >= best.get(node, math.inf):
            continue
        point = db.execute("SELECT lat,lon FROM nodes WHERE id=?", (node,)).fetchone()
        if point is None:
            continue
        coords[node], best[node], prev[node], origins[node] = point, score, None, i
        heapq.heappush(queue, (score + heuristic(point) + min_penalty, score, node))
    while queue:
        estimate, cost, node = heapq.heappop(queue)
        if estimate > bound or (winner is not None and estimate >= bound):
            break
        if cost != best[node]:
            continue
        record_expansion(metrics)
        if node in penalties and cost + penalties[node] <= bound:
            bound = cost + penalties[node]
            winner = node
        for nxt, factor, lat, lon in db.execute(edge_sql, (node, *(classes or ()))):
            if not math.isfinite(factor) or factor <= 0:
                raise ValueError("Invalid railway edge weight")
            point = (lat, lon)
            new_cost = cost + haversine(coords[node], point) * factor
            if new_cost >= best.get(nxt, math.inf):
                continue
            estimate = new_cost + heuristic(point) + min_penalty
            if estimate > bound or (winner is not None and estimate >= bound):
                continue
            coords[nxt], best[nxt], prev[nxt], origins[nxt] = point, new_cost, node, origins[node]
            heapq.heappush(queue, (estimate, new_cost, nxt))
    if winner is None:
        return None
    i = origins[winner]
    j = next(j for j, (_, node) in enumerate(goals) if node == winner)
    path = []
    cursor = winner
    while cursor is not None:
        path.append(coords[cursor])
        cursor = prev[cursor]
    path.reverse()
    length = sum(haversine(a, b) for a, b in zip(path, path[1:]))
    if len(path) < 2 or length > max_length or best[winner] - scores[i] > max_cost:
        return None
    return i, j, path, length, best[winner] + penalties[winner]


def leg_length_limit(a, b):
    direct = haversine(a, b)
    return max(direct * 2.5, direct + 15000.0)


def best_route_path(db, candidates, limits, *, min_factor=0, classes=None,
                    metrics=None, diagnostics=False, snap_penalty=3.0):
    """Find a minimum-score path through the ordered station candidate sets.

    A state is (leg, rail node). Railway edges stay in the current leg;
    visiting a candidate of the next station permits a transition to the
    next layer at that exact node, paying its snap penalty. A* can thus
    prove one complete route optimal without reaching every candidate.

    The fast search relaxes the individual leg cost/length constraints,
    then checks the winning path against them. If it is invalid, or the
    working set exceeds its budget, the caller uses the existing per-pair
    solver (None). An exhausted relaxed search proves that no valid route
    exists and returns a failure result. No station is skipped and no
    independent legs are stitched.
    """
    last = len(candidates) - 1
    penalties = [{node: distance * snap_penalty for distance, node in choices}
                 for choices in candidates]
    points = {}
    anchors, radii, min_penalties = [], [], []
    for choices, penalty in zip(candidates, penalties):
        for _, node in choices:
            point = db.execute("SELECT lat,lon FROM nodes WHERE id=?", (node,)).fetchone()
            if point is None:
                return None
            points[node] = point
        anchor = points[choices[0][1]]
        anchors.append(anchor)
        radii.append(max(haversine(anchor, points[node]) for _, node in choices))
        min_penalties.append(min(penalty.values()))

    # Stations are enclosed by geographic balls. Their separation gives a
    # lower bound on every remaining leg. Together with the distance to the
    # next ball and minimum remaining snap penalties this is a consistent
    # A* heuristic, including at a station-layer transition.
    tail = [0.0] * (last + 1)
    for i in range(last - 1, -1, -1):
        gap = max(0.0, haversine(anchors[i], anchors[i + 1]) - radii[i] - radii[i + 1])
        tail[i] = gap * min_factor + min_penalties[i + 1] + tail[i + 1]

    # Any route that passes all existing per-leg checks fits this bound.
    max_score = sum(limit * 3.0 for limit in limits) + sum(
        max(penalty.values()) for penalty in penalties) + 1e-6
    best, prev = {}, {}
    queue = []
    edge_sql = outgoing_sql(classes)
    edge_params = classes or ()

    def relax(leg, node, point, cost, parent):
        state = (leg, node)
        if cost >= best.get(state, math.inf) or cost > max_score:
            return
        estimate = cost
        if leg < last:
            to_goal = max(0.0, haversine(point, anchors[leg + 1]) - radii[leg + 1])
            # Triangle inequality: no physically plausible path can pass
            # outside this corridor. This is safe even on legacy graphs.
            from_start = max(0.0, haversine(point, anchors[leg]) - radii[leg])
            if from_start + to_goal > limits[leg] + 1e-6:
                return
            estimate += to_goal * min_factor + min_penalties[leg + 1] + tail[leg + 1]
            if estimate > max_score:
                return
        points[node] = point
        best[state] = cost
        prev[state] = parent
        # Prefer progress through the station sequence on equal estimates.
        heapq.heappush(queue, (estimate, -leg, cost, node))

    for _, node in candidates[0]:
        relax(0, node, points[node], penalties[0][node], None)

    winner = None
    furthest_leg = 0
    while queue:
        if len(best) > GLOBAL_STATE_LIMIT or len(queue) > GLOBAL_STATE_LIMIT:
            if diagnostics:
                log("OSM whole-route search: working-set limit reached")
            return None
        _, negative_leg, cost, node = heapq.heappop(queue)
        leg = -negative_leg
        state = (leg, node)
        if cost != best[state]:
            continue
        furthest_leg = max(furthest_leg, leg)
        if leg == last:
            winner = state
            break
        record_expansion(metrics, leg + 1)
        point = points[node]
        if node in penalties[leg + 1]:
            relax(leg + 1, node, point, cost + penalties[leg + 1][node], state)
        for nxt, factor, lat, lon in db.execute(edge_sql, (node, *edge_params)):
            if not math.isfinite(factor) or factor <= 0:
                raise ValueError("Invalid railway edge weight")
            next_point = (lat, lon)
            new_cost = cost + haversine(point, next_point) * factor
            relax(leg, nxt, next_point, new_cost, state)

    if winner is None:
        if diagnostics:
            log(f"OSM whole-route search: exhausted at most {furthest_leg}/{last} legs")
        return {"ok": False, "reason_code": "no_connection",
                "reason": "Keine plausible Bahnverbindung über alle Halte gefunden"}

    # Reconstruct the path and the exact occurrence of every station. The
    # transition changes only the layer, not the physical node.
    states = []
    cursor = winner
    while cursor is not None:
        states.append(cursor)
        cursor = prev[cursor]
    states.reverse()
    polyline = [points[states[0][1]]]
    stop_indices = [0]
    start_score = best[states[0]]
    length = 0.0
    for previous, state in zip(states, states[1:]):
        if state[0] == previous[0]:
            point = points[state[1]]
            length += haversine(polyline[-1], point)
            polyline.append(point)
        else:
            leg = previous[0]
            weighted_cost = best[previous] - start_score
            if (len(polyline) - 1 <= stop_indices[-1]
                    or length > limits[leg] or weighted_cost > limits[leg] * 3.0):
                if diagnostics:
                    log(f"OSM whole-route search: leg {leg + 1}/{last} failed validation")
                return None
            stop_indices.append(len(polyline) - 1)
            start_score = best[state]
            length = 0.0
    return {"ok": True, "polyline": polyline, "stop_indices": stop_indices}


def route_result(db, polyline, stop_indices, profile, classes):
    metadata = dict(db.execute("SELECT key,value FROM metadata"))
    return {
        "ok": True,
        "polyline": polyline,
        "stop_indices": stop_indices,
        "snapped_stops": len(stop_indices),
        "source": "OpenStreetMap",
        "source_metadata": {**metadata, "router_version": ROUTER_VERSION,
                            "requested_profile": profile,
                            "effective_profile": profile if classes else "auto"},
    }


def route_with_candidates(db, coords, candidates, limits, profile, classes, *,
                          min_factor=0, spatial=False, metrics=None, diagnostics=False):
    """Run the existing whole-route and per-leg searches on fixed stop candidates."""
    if len(coords) > 2:
        if diagnostics:
            log(f"OSM whole-route search: {len(limits)} legs")
        if metrics is not None:
            metrics["stage"] = "whole-route"
        result = best_route_path(
            db, candidates, limits, min_factor=min_factor, classes=classes,
            metrics=metrics, diagnostics=diagnostics,
        )
        if result is not None:
            if metrics is not None:
                metrics["global_search"] = "accepted" if result["ok"] else "unreachable"
            if not result["ok"]:
                return result
            return route_result(db, result["polyline"], result["stop_indices"], profile, classes)
        if diagnostics:
            log("OSM whole-route search: falling back to per-leg solver")
        if metrics is not None:
            metrics["global_search"] = "fallback"

    # Dynamic programming:
    # For each candidate at a stop, find the least-cost connected path
    # from the preceding stops.
    snap_penalty = 3.0
    scores = [
        distance * snap_penalty
        for distance, node in candidates[0]
    ]

    backtrack = []
    segment_paths = []

    for leg in range(len(coords) - 1):
        max_leg_length = limits[leg]
        if metrics is not None:
            metrics["stage"] = "per-leg"
            metrics["leg"] = leg + 1

        next_scores = [
            float("inf")
            for _ in candidates[leg + 1]
        ]

        previous_indices = [
            None for _ in candidates[leg + 1]
        ]

        paths = {}
        if diagnostics:
            log(f"OSM leg {leg + 1}/{len(coords) - 1}: {len(candidates[leg])} start, "
                f"{len(candidates[leg + 1])} goal candidates; A*={'on' if min_factor else 'off'}, "
                f"spatial={'on' if spatial else 'off'}")
        if leg == len(coords) - 2:
            winner = best_final_path(
                db, candidates[leg], scores, candidates[leg + 1],
                max_leg_length, max_leg_length * 3.0, min_factor=min_factor,
                classes=classes, metrics=metrics, snap_penalty=snap_penalty,
            )
            if winner is not None:
                i, j, path, length, score = winner
                next_scores[j] = score
                previous_indices[j] = i
                paths[(i, j)] = (path, length)
                backtrack.append(previous_indices)
                segment_paths.append(paths)
                scores = next_scores
                continue
            if diagnostics:
                log("OSM final leg: falling back to per-candidate search")

        for i, (start_distance, start_node) in enumerate(
            candidates[leg]
        ):
            if not math.isfinite(scores[i]):
                continue

            results = shortest_paths(
                db, start_node, [node for _, node in candidates[leg + 1]],
                max_leg_length * 3.0, min_factor=min_factor, classes=classes, metrics=metrics,
            )
            for j, (end_distance, end_node) in enumerate(candidates[leg + 1]):
                result = results.get(end_node)
                if result is None:
                    continue
                path, weighted_cost = result
                if len(path) < 2:
                    continue
                length = sum(haversine(a, b) for a, b in zip(path, path[1:]))
                if length > max_leg_length:
                    continue
                score = scores[i] + weighted_cost + end_distance * snap_penalty
                if score < next_scores[j]:
                    paths[(i, j)] = (path, length)
                    next_scores[j] = score
                    previous_indices[j] = i

        if not any(math.isfinite(x) for x in next_scores):
            return {
                "ok": False,
                "reason_code": "no_connection",
                "reason": (
                    f"Keine plausible Bahnverbindung zwischen "
                    f"Halt {leg + 1} und Halt {leg + 2} gefunden"
                ),
            }

        backtrack.append(previous_indices)
        segment_paths.append(paths)
        scores = next_scores

    # Backtrack to reconstruct the best sequence of candidates.
    selected = [None] * len(coords)
    selected[-1] = min(
        range(len(scores)),
        key=lambda i: scores[i],
    )

    for leg in range(len(coords) - 2, -1, -1):
        previous = backtrack[leg][selected[leg + 1]]

        if previous is None:
            return {
                "ok": False,
                "reason": "Die zusammenhängende Route konnte nicht rekonstruiert werden",
            }

        selected[leg] = previous

    # Join individual legs into one polyline.
    merged = []
    stop_indices = [0]

    for leg in range(len(coords) - 1):
        i = selected[leg]
        j = selected[leg + 1]

        result = segment_paths[leg].get((i, j))

        if result is None:
            return {
                "ok": False,
                "reason": "Interner Fehler bei der Routenzusammenführung",
            }

        path, length = result

        if merged:
            path = path[1:]

        merged.extend(path)
        stop_indices.append(len(merged) - 1)

    return route_result(db, merged, stop_indices, profile, classes)


# Keep German route failure messages: the worker uses them for
# classification and displays them in the existing German UI.
def route(db_path, stops, profile="auto", *, use_astar=True, metrics=None, diagnostics=False):
    if len(stops) < 2:
        raise ValueError(
            "Mindestens zwei Halte mit Koordinaten sind erforderlich"
        )

    db = sqlite3.connect(Path(db_path).resolve().as_uri() + "?mode=ro", uri=True)

    try:
        if profile not in PROFILES:
            raise ValueError("Unbekanntes Routingprofil")
        columns = {row[1] for row in db.execute("PRAGMA table_info(edges)")}
        classes = PROFILES[profile] if profile != "auto" and "railway" in columns else None
        spatial = db.execute("SELECT 1 FROM sqlite_master WHERE name='node_spatial'").fetchone() is not None
        # Only use a proven lower bound; legacy databases need no full edge scan.
        indexed = db.execute("SELECT 1 FROM sqlite_master WHERE name='edges_factor'").fetchone()
        min_factor = 0
        if use_astar and indexed:
            value = db.execute("SELECT min(factor) FROM edges").fetchone()[0]
            if value is not None and math.isfinite(value) and value > 0:
                min_factor = value
        coords = []

        for stop in stops:
            if not isinstance(stop, list) or len(stop) != 2:
                raise ValueError(
                    "Jeder Halt muss [Breitengrad, Längengrad] enthalten"
                )

            lat, lon = float(stop[0]), float(stop[1])

            if not (-90 <= lat <= 90 and -180 <= lon <= 180):
                raise ValueError("Ungültige geografische Koordinaten")

            coords.append((lat, lon))

        # Fetch the larger candidate pool once. nearest_nodes already sorts
        # all matching nodes before slicing; normal routing still uses eight.
        if diagnostics:
            log(f"OSM router v{ROUTER_VERSION}: snapping {len(coords)} stops; "
                f"A*={'on' if min_factor else 'off'}, spatial={'on' if spatial else 'off'}")
        available = [
            nearest_nodes(db, coord, limit=RETRY_SNAP_CANDIDATE_LIMIT,
                          classes=classes, spatial=spatial)
            for coord in coords
        ]
        if any(not choices for choices in available):
            return {
                "ok": False,
                "reason": (
                    "Mindestens ein Halt liegt nicht nahe genug "
                    "an einem verwendbaren OSM-Bahnknoten"
                ),
            }

        limits = [leg_length_limit(a, b) for a, b in zip(coords, coords[1:])]
        if metrics is not None:
            metrics["legs"] = len(limits)
            metrics["candidate_attempts"] = []
        candidate_limits = [SNAP_CANDIDATE_LIMIT]
        if any(len(choices) > SNAP_CANDIDATE_LIMIT for choices in available):
            candidate_limits.append(RETRY_SNAP_CANDIDATE_LIMIT)

        for limit in candidate_limits:
            candidates = [choices[:limit] for choices in available]
            if metrics is not None:
                metrics["candidate_attempts"].append(limit)
                metrics["candidate_limit"] = limit
            if diagnostics:
                log(f"OSM routing: up to {limit} candidates per stop")
            result = route_with_candidates(
                db, coords, candidates, limits, profile, classes,
                min_factor=min_factor, spatial=spatial,
                metrics=metrics, diagnostics=diagnostics,
            )
            if result["ok"]:
                result["source_metadata"]["snap_candidate_limit"] = limit
                return result
            if result.get("reason_code") != "no_connection":
                return result
            if limit != candidate_limits[-1] and diagnostics:
                log(f"OSM routing: no plausible connection with {limit} candidates; "
                    f"retrying with up to {candidate_limits[-1]} within the same station radius")
        if len(candidate_limits) > 1:
            result["reason"] += f" (auch mit bis zu {candidate_limits[-1]} Gleiskandidaten je Halt)"
        return result

    finally:
        db.close()


def route_for_ride(db_path, stops, profile="auto", ride=None, **options):
    """Prefer the full train route, retry only the exact ridden interval."""
    if ride is None:
        return route(db_path, stops, profile, **options)
    if (not isinstance(ride, list) or len(ride) != 2
            or any(type(i) is not int for i in ride)
            or not 0 <= ride[0] < ride[1] < len(stops)):
        raise ValueError("Invalid ridden route interval")
    start, end = ride
    partial = start != 0 or end != len(stops) - 1
    if any(stop is None for stop in stops[start:end + 1]):
        return {"ok": False, "reason": "Mindestens ein Halt hat keine Koordinaten"}
    if all(stop is not None for stop in stops):
        result = route(db_path, stops, profile, **options)
        if result.get("ok") or not partial:
            return result
        reason = result.get("reason", "")
        if (result.get("reason_code") != "no_connection"
                and not reason.startswith(("Mindestens ein Halt liegt nicht nahe genug",
                                           "Die zusammenhängende Route konnte nicht rekonstruiert werden"))):
            return result
    elif not partial:
        return {"ok": False, "reason": "Mindestens ein Halt hat keine Koordinaten"}
    log("OSM full train route unavailable; retrying ridden section only")
    result = route(db_path, stops[start:end + 1], profile, **options)
    if result.get("ok"):
        result["route_scope"] = [start, end]
        result.setdefault("source_metadata", {})["route_scope"] = [start, end]
    elif start and result.get("reason"):
        # Diagnostics still address positions in the original full route.
        import re
        result["reason"] = re.sub(r"Halt ([0-9]+)",
                                  lambda m: f"Halt {int(m[1]) + start}", result["reason"])
    return result


def main():
    if len(sys.argv) >= 2 and sys.argv[1] == "import" and len(sys.argv) == 4:
        try:
            import_pbf(sys.argv[2], sys.argv[3])
        except Exception as exc:
            log(f"Import FAILED: {exc}")
            sys.exit(1)
        print(json.dumps({"ok": True, "database": sys.argv[3]}), flush=True)
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "route" and len(sys.argv) == 3:
        try:
            request = json.load(sys.stdin)
            result = route_for_ride(sys.argv[2], request.get("stops", []), request.get("profile", "auto"), request.get("ride"), metrics={"log_progress": True}, diagnostics=True)
        except Exception as exc:
            result = {"ok": False, "reason": str(exc)}
        print(json.dumps(result, separators=(",", ":")), flush=True)
        return
    print(__doc__, file=sys.stderr)
    sys.exit(2)


if __name__ == "__main__":
    main()
