# Unused route geometry

The `polylines` table can be shared by multiple completed journeys and active
check-ins. Both `journeys.polyline_id` and `in_transit.polyline_id` are foreign
keys. Replacing a route or deleting a journey leaves the former geometry
available in the database; the existing maintenance command does not prune it.

## Read-only inventory

Run from the application directory, against the normal database:

    perl index.pl polylinecleanup check

In the Docker setup where the web service is named `web`:

    docker compose exec web perl index.pl polylinecleanup check

The report counts total geometry rows, referenced rows and unreferenced rows
by source (not trips or exact disk bytes). A shared geometry counts once.
A cancelled journey or an active check-in also protects its track.
An empty table prints only the headings. The report makes no changes.

## Optional cleanup

Only unreferenced OSM tracks may be deleted by this command. Backend and GPX
tracks are reported but retained, even if unreferenced. Take a PostgreSQL
backup first. Do not run automatic or online pruning: existing backend and
upload writers can look up/insert a track and attach it to a journey in
separate statements. A cleanup running between those statements could
otherwise invalidate the ID before it is attached.

Stop **all** application and worker processes that use this database, leaving
PostgreSQL running. In the fork's Docker setup, service names are `web`,
`worker` and `osm-worker` (adapt if your Compose file uses different names):

    docker compose stop web worker osm-worker
    docker compose run --rm --no-deps --entrypoint perl web index.pl polylinecleanup prune --offline
    docker compose up -d
    docker compose exec web perl index.pl polylinecleanup check

The command bypasses the normal Docker entrypoint, which would otherwise
start the web server. The `--offline` flag confirms that the operator stopped
all writers; it cannot detect every process automatically. A short lock
timeout and NOWAIT table locks make the cleanup fail without deletion if
another conflicting database transaction is running. Within that transaction
the DELETE rechecks both references and the source. Foreign keys remain
enabled as an additional safeguard.

No trip, linked track, route preview, statistics or SQLite OSM graph is changed.
A second prune with no intervening changes should remove zero tracks.
PostgreSQL ordinarily reuses the space freed by deletion; physical database
files do not necessarily shrink. Do not run VACUUM FULL for this small cleanup.

## Tests

    python3 t/polyline-cleanup-test.py

The offline test uses the same SQL predicates with an in-memory SQLite fixture.
The PostgreSQL-specific transaction/locking path is covered by the integration
test in `t/journey-stats.t` on a dedicated test database, never on production.
