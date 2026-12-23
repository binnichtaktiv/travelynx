# Correcting a reconstructed historical train route

A manually entered journey with a nonempty OSM track has a **Route korrigieren**
action below its map. Choose the affected pair of original stops and enter
one or more intervening stations (in travel order). Add and remove additional
fields as needed; there is no fixed waypoint count. The normal worker timeout
and HTTP request size limit still apply. The names are resolved
against the original journey's station backend. The full route is computed
with these extra routing-only stops; the saved timetable stops and times
remain unchanged. The additional points have no EVA markers in the resulting
geometry.

The existing worker processes the request using the same routing algorithm
and per-user active-job constraint as missing-route reconstruction. Schema
v79 adds three nullable fields to the existing reconstruction queue and a
lookup index; it does not modify existing journeys, polylines or jobs.
Correction jobs do not affect the bulk "last calculation" display.

The old (purple) and proposed (green) rides can be compared on the correction
page. Only explicit adoption changes the journey's track and updates distances
and cached statistics using the existing model method. Discard, routing errors,
worker restart and a stale draft do not change the stored journey. Adoption
locks the journey and checks the owner, source, full route, ride occurrences,
times and current geometry. Imported GPX and backend tracks are excluded.

The latest draft per journey is retained until discarded, adopted, replaced by
a new correction or the journey is deleted. This deliberately does not support
automatic alternative generation or map editing. Every correction recomputes the full train route with the selected via
stations and all previously adopted constraints on other ridden segments.
Only the selected segment is edited per preview. Empty all via fields of a
corrected segment to remove its constraints on the next adoption.

Adopted waypoints are stored in the OSM polyline's source metadata. They are
bound to the ordered passenger stop IDs, coordinates, backend, routing
profile and ridden occurrences; no schema migration is necessary. A
previously corrected journey from an older version has its geometry but not
the old waypoint list, which cannot be reconstructed reliably.

For **Fahrt wiederholen**, a checkbox allows the earlier OSM track to be
reused without routing. It is intentionally opt-in: the same stops do not
prove that two historical trains took the same path. The source must belong
to the same user and both journeys must be manual, non-cancelled and have
identical route signatures. The existing polyline ID is shared, with
distances and statistics updated for the new journey. Later corrections
attach a different geometry/metadata record without mutating shared records.
If incompatible, the new journey is saved without an OSM track.

## Tests

Offline, from the source directory:

    python3 t/osm-router-test.py
    perl t/osm-process-test.pl
    perl t/osm-parallel-test.pl
    prove -l t/osm-contract.t t/osm-correction.t
    prove -l t/assets.t
    node t/service-worker-test.cjs
    node t/asset-theme-test.cjs

The HTTP/DB test in `t/journey-stats.t` uses an isolated test schema and a
simulated worker result. Run it only with a dedicated test database, not the
production DB.

On a deployed instance, use an existing manually entered OSM journey:
calculate a preview via several known intermediate stations (including more than three); check both paths, leave
and reopen the page, discard the preview, and verify the saved route is
unchanged. Repeat and adopt. Compare the map, distance and statistics. Try
an unknown station and check that GPX tracks have no correction button.

After adopting, reopen the correction form and check the saved waypoints.
Correct a second segment and adopt; verify that switching back to the first
shows its original waypoints. Clear the first segment and adopt: only the
second segment should remain constrained. Repeat the journey with the route
checkbox selected; check the map and its correction form. Repeat again
with a different stop or with the checkbox off; no OSM track should appear.

### Known real-graph regression routes

After updating the router or the OSM graph, run from the deployment directory
when the OSM worker is idle:

```sh
docker compose exec -T osm-worker nice -n 5 python3 -B scripts/osm-route-regression.py
```

Five public example cases cover Essen–Duisburg, Dortmund–Düsseldorf,
Bochum–Essen–Duisburg, a 12-stop Ruhr/Rhine corridor to Koblenz, and a
route through Hagen, Wuppertal and Solingen to Köln Messe/Deutz.
All coordinates are resolved by exact station names from the installed
offline IRIS table; no recorded user itinerary is used.
Each test prints its input coordinates for reproducibility. Distance bands
are deliberately broad plausibility ranges, not exact historical alignments.
Every case must succeed, retain all stop markers in order within the router's
station radius and contain more geometry than station-to-station lines.
The test does not assert an identical choice of parallel tracks.

The script uses the same router CLI and mounted read-only SQLite graph as the
worker. It runs one process at a time and neither accesses PostgreSQL nor
writes journeys, statistics, or the graph. The timeout defaults to the
worker's TRAVELYNX_OSM_TIMEOUT (600 seconds if unset) **per route**. A failed
case is reported without skipping subsequent cases. Exit status is nonzero
if any case fails. The default profile is rail, matching the train service
profile used by the current application. To test the auto profile or run one
route only:

```sh
docker compose exec -T osm-worker nice -n 5 python3 -B scripts/osm-route-regression.py --case ruhr-three-stops --profile auto
```

Without a graph, run `python3 -B t/osm-route-regression-test.py`. CI uses a
tiny temporary graph to exercise the harness and router CLI; this does not
replace the real-graph check on the server.
