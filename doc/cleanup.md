# Maintenance log

The sections below describe successive changes in chronological order. Later sections supersede earlier implementation details and defaults.

## Initial maintenance pass

No schema or rail.sqlite migration. Existing routes are not recalculated automatically.

- Routing uses one bounded multi-target Dijkstra search per starting candidate rather than one per pair. Weighted cost is used consistently for candidate selection. Existing graph schema is retained.
- Worker fetches IDs and track-presence flags, then reads each missing journey individually. Router subprocess has a 120-second limit plus 5-second termination grace; stderr is logged on process failure. Full train routes remain necessary for existing repeated-stop matching.
- GPX uploads are limited to 10 MiB and 200,000 points; XML external loading is disabled, DTDs rejected, coordinates validated. New GPX tracks are marked `gpx`; existing source labels are unchanged.
- At this stage, assets were synchronized with manual releases and versioned symlinks (both retired in phase 5.2).
- Offline checks: `python3 t/osm-router-test.py`, `perl t/osm-process-test.pl`, and the then-current asset version check (replaced by `t/assets.t` in phase 5.2). These are also in CI.

Remaining work: PostgreSQL/Mojolicious integration tests, actual rail graph performance benchmarks, routing profiles (require graph schema/import changes), upstream dependency review, CSS consolidation and worker lifecycle redesign. No production deployment has been tested. GNU timeout is required (provided by coreutils in the Debian image).

## Parallel reconstruction

Set `TRAVELYNX_OSM_PARALLEL` in the osm-worker service environment to 1, 2 (default), or 3. Recreate the worker after changing it. Each batch starts at most that many external routers, with nice +5 and the existing timeout. The parent alone validates and commits tracks and updates progress. Batches wait for all members before starting another batch; progress may arrive in bursts. The SQLite graph remains read-only and no migration is needed. A single journey is not accelerated by this change. Monitor RAM and swap before increasing concurrency. Run `perl t/osm-parallel-test.pl` for the offline process tests.

## Routing phase 2

New imports store the actual railway class on each edge, create an R-tree for station snapping and an index on edge weights. The router uses a multi-target A* heuristic based on the minimum edge weight when that index exists. Legacy graphs remain readable: they use Dijkstra and unrestricted routing, with the effective profile recorded in metadata. Explicit non-rail journeys (recognized bus/ferry types) are rejected before routing. Unknown types retain automatic routing. Profiles are conservative and do not infer historical infrastructure. Full train routes remain necessary for occurrence-based stop matching.

To enable A* and spatial lookup on an existing graph without reimporting, stop the OSM worker, back up the SQLite file, and run the following SQL on the host against the actual database (not its read-only container mount):

```sql
BEGIN IMMEDIATE;
CREATE INDEX IF NOT EXISTS edges_factor ON edges(factor);
CREATE VIRTUAL TABLE IF NOT EXISTS node_spatial USING rtree(id,min_lat,max_lat,min_lon,max_lon);
INSERT OR REPLACE INTO node_spatial SELECT id,lat,lat,lon,lon FROM nodes;
COMMIT;
```

Allow sufficient free disk space. This does not recover railway classes; a new PBF import is needed for strict profiles. Existing PostgreSQL tracks are unchanged. Run `python3 scripts/osm-router-benchmark.py rail.sqlite request.json` to compare search counts and elapsed time (second run may benefit from filesystem cache). No production speedup is claimed without measurements.

## Routing timeout correction (router v5)

The final leg (the entire search for a two-stop journey) now searches from all start candidates at once, including their accumulated scores. It stops when the cheapest destination including its snap penalty is proven, rather than trying to reach every candidate. Intermediate legs still retain their candidate states. If the fast path violates the existing length/cost or nonempty-path checks, the prior per-candidate solver is used. Dijkstra no longer evaluates unused A* distances; the A* heuristic uses one geographic lower bound per node. The spatial and edge lookups use explicit join order. Existing SQLite graphs, tracks, profiles and PostgreSQL schema are unchanged. Router stderr, including the last search progress, is retained on timeout. No real-network benchmark is implied by the synthetic regression test.

Run `python3 t/osm-router-test.py` and `perl t/osm-parallel-test.pl` before building. For a live test, rerun a previously timed-out two-stop trip and inspect `docker compose logs --since=15m osm-worker`. If it still fails, the timeout message now identifies the router version, active indexes, search leg and (for long searches) expansion count. Keep the existing timeout and the backup of rail.sqlite.

## Phase 3 – internal cleanup

Queue SQL now lives in `Model/OSMJobs.pm`. The existing v77 partial unique index handles duplicate enqueue requests atomically; the HTTP controller retains CSRF and user checks. Worker job claiming, restart recovery, progress and completion preserve the existing schema and batch semantics. `Helper/OSMConfig.pm` centralizes OSM settings and `Helper/OSMRoute.pm` owns the Perl/Python coordinate and stop-marker contract. The Python routing algorithm, SQL graph, UI assets and Dockerfile are unchanged. The original 120-second limit mentioned above was subsequently replaced by the configurable 600-second default in the timeout hotfix. Existing active-job recovery still relies on the dedicated worker's session advisory lock.

The PostgreSQL helper now registers its timezone callback once per connection pool, rather than adding another identical listener on each helper invocation. A missing account export status (`NULL`) is normalized to zero at `Model/Users.pm::get_export`. The example config now uses a quiet Git lookup with a nonempty fallback. Existing deployment configs are not replaced; if a mounted `travelynx.conf` still contains `version => qx{git describe --dirty} // 'experimental',`, change that line to `version => qx{git describe --dirty 2>/dev/null} || 'experimental',` or a fixed version string. The Docker build still supplies its version after config loading.

Run `prove -l t/osm-contract.t` for the boundary and configuration checks. The existing authenticated integration test now covers the PostgreSQL queue lifecycle and export status. Run integration tests only against a dedicated test database. `AGENTS.md` describes the architecture and invariants for future edits.


## Multi-stop routing timeout correction (router v6)

A correction with several routing-only waypoints exposed the same unreachable
station-candidate issue on intermediate legs. Router v5 optimizes only the
last leg. For three or more stations, v6 first searches one layered graph:
each state consists of a rail node and the current leg. It may advance to the
next leg only at a candidate of the next station. Thus the same physical
node joins the incoming and outgoing geometry and repeated station
occurrences remain distinct.

A* lower bounds use the geographic separation of the station candidate
sets, the minimum indexed edge factor and remaining snap penalties. A
geographic corridor excludes nodes that cannot lie on a path within the
existing leg length limit. Search stops when one minimum-score full route
is proven, instead of computing a path to every platform independently.
The same edge weights, snap penalties, railway profiles and original
length/cost limits are retained. The whole-route result is accepted only
after checking every leg, including nonempty geometry and strictly
advancing stop markers. For an invalid winner or an excessive working set
(250,000 states/queue entries), the previous per-leg solver is retained.
An exhausted relaxed search can report that no plausible connection exists
without repeating the same work. Very difficult fallback routes can still
reach the configured worker timeout.

Two-stop routes retain the v5 fast path, with no change to station snapping,
graph imports, the database schema, worker parallelism or the time limit.
The router version in new OSM metadata is 6. Progress messages include the
current search phase and leg even when earlier diagnostic lines are truncated.

In an offline synthetic regression with six stops and disconnected platform
candidates, indexed A* required 2,111 rather than 41,974 expanded nodes
(about 95% fewer), with identical geometry and station indices. With
A* disabled on the same graph, the fixture also improves. Tests cover
non-greedy platform selection, profile restrictions, unconnected routes,
repeated stops, both leg limits and memory-budget fallback. These are not
measurements on the deployed German railway graph.

Run the usual offline checks before rebuilding the image. Try a correction
with multiple waypoints and compare the complete preview; also run a two-stop
public example route.
If a timeout remains, the recent osm-worker log now identifies the phase
and leg. No rail.sqlite rebuild or database migration is needed.

## Additional journey details UI

The detail page uses a responsive journey overview, duration/distance/speed
metrics and an ordered stop timeline. The existing map, privacy controls,
editing, related journeys, downloads and route correction remain in place.
Duration is calculated from complete valid timestamp pairs in
`Helper/JourneyDetails.pm`, including overnight trips and clock changes.
Copied timetable times are labelled as such; actual or estimated values
are distinguished, with the scheduled duration shown when it differs.
If a legacy timetable entry contains separately edited real timestamps,
these are shown as recorded times, not as confirmed actual times. Cancelled
journeys show planned duration only. The average speed shown on this page
uses the displayed duration. Database schema, stored data, statistics
and routing are unchanged.

Run `prove -l t/journey-details.t` and the asset verification. In the
running app, open a historical journey, a delayed journey, and a public
journey; check the duration, route, permissions and contrast on a narrow
screen and desktop. The existing integration tests in `t/journey-stats.t`
also cover the new duration display (use an isolated test database).


## Phase 4 – history and statistics consistency

Statistics now use the same elapsed-time calculation as the journey details.
Timetable-only and estimated durations are included, but they no longer count
as measured delays. Missing or invalid duration pairs are excluded from
duration averages; planned times can serve as an explicitly labelled fallback.
Delay coverage is shown separately for departure and arrival, and yearly
punctuality uses only journeys with both comparisons. Manual actual-only
quick entries with identical copied timestamps do not establish punctuality.
For new actual entries, independently supplied timetable/actual comparisons
are recorded in existing JSON user data, so an explicitly confirmed zero
delay still counts. Older labelled manual actual entries with identical
timestamps are treated conservatively as unknown unless this metadata exists;
older entries without a quality label retain their existing interpretation.
No old journey records are rewritten.

Date filters use half-open calendar periods in Europe/Berlin; the map's
inclusive end date is converted to the following calendar day. All-time
statistics include pre-2000 journeys. Daily history groups by the recorded
departure, including delays across midnight. Different mapped tracks are
retained even if their endpoints and point counts match; identical geometry
in either direction is deduplicated.

Cache results carry an internal calculation version in the existing JSON
column. Old cache entries are rebuilt lazily on access. Journey mutations
and cache invalidation use the same transaction, including route correction,
GPX upload, repeat, undo and multi-field edit. A per-user transaction advisory
lock (782212) prevents cache-miss readers from reinserting stale results.
Writers lock the journey first, then invalidate; cache computation does not
lock journey rows. The edit path updates all fields and recomputes distance
once. Ordinary cache misses select only the statistics fields and use the
existing (user_id, real_departure) index, without decoding route/track JSON
or constructing per-journey DateTime objects. The yearly review still reads
the detailed records it needs. These improvements are not measured server
benchmarks.

No new dependencies, migrations, graph rebuild, periodic cleanup or changes
to router/worker settings or static assets are required. Run
`prove -l t/journey-details.t t/history-consistency.t` for offline regression
tests. The expanded `t/journey-stats.t` exercises real PostgreSQL cache
refresh, route preview/adoption, calendar boundaries and multi-field edits;
run it only on a dedicated test database.


## Adaptive station candidates (router v7)

A three-stop case can fail even when each leg is independently routable:
the closest station candidates may not support a consistent connection.
The expanded candidate pool addresses this problem without assuming a
missing railway connection or increasing the station search radius.
The synthetic regression below exercises this condition.

The router now collects up to 24 candidates within the original 300 m
radius and uses only the closest eight for its first attempt. On a
no-connection result it retries once with the complete collected pool,
if there are any additional candidates. An ordinary successful route,
an internal error, or a station with no usable nearby nodes does not
cause another search. The entire ordered journey is solved again;
individual geometries are never stitched across incompatible nodes.
The original railway profile, edge weights, physical leg limits,
whole-route memory limit and worker timeout are preserved. New successful
tracks record router version 7 and the candidate cap used in their source
metadata. A failed expanded attempt is mentioned in the worker's reason.

The offline fixture reproduces two individually routable legs that have
no common usable station candidate until the ninth node is included.
Tests also cover a successful first attempt, per-leg fallback, a
genuinely disconnected graph, and unchanged radius and profile
restrictions. No graph import, database migration or asset revision
is needed. Run the public real-graph example cases after deployment to check the
installed graph.

## Timed GPX exports

Dawarich expects a timestamp on every track point. GPX downloads now
select the ridden section of the stored geometry, matching the ordered
station markers (including repeated stops and partial GPX uploads).
Actual departure and arrival timestamps take precedence over a complete
scheduled pair. Point timestamps are estimated by cumulative distance
and exported as UTC ISO 8601 times. They are not GPS measurements.
The exported geometry uses iterative Ramer-Douglas-Peucker thinning
with a fixed 10 m tolerance in the local metre projection, as in the
standalone Python simplifier. Endpoints and existing station markers
are retained. The stored geometry, route and JSON export are unchanged.
The point times are calculated using the resulting track length. GPX
descriptions include original/exported point counts, distances and the
percentage length change. If the simplified track still has more points
than available unique seconds, the export rejects the impossible time
interval instead of lowering spatial accuracy or dropping station markers. When geometry is missing, the existing
station-only fallback is explicitly identified in the GPX description.
A cancelled ride, missing time pair, invalid coordinates or ambiguous
section produces an error instead of misleading location data.
The attachment filename and internal GPX title prefer the public line
(e.g. RE 3 rather than NX 12345). Long-distance trains use their train
number; absent line information falls back to type and number. The
filename includes origin, destination and local departure date, with
a UTF-8 filename and ASCII fallback.
JSON exports retain their previous full-route format. Run
`prove -l t/gpx-export.t`; the HTTP/XML test also runs when the full
application dependencies are available (no PostgreSQL required).

The monthly and yearly history date headings also offer a daily GPX download.
The authenticated endpoint reads the current user's non-cancelled journeys
in the same local calendar-day range as the history view. A journey crossing
midnight belongs to its departure day and is exported in full. All journeys
of that day are exported, regardless of history filters. Each ride uses the
individual GPX helper and becomes a separate named track with one segment.
Tracks are sorted by their exported departure times, and their timestamps
are unchanged even when journeys overlap. No transfer or waiting points are
invented. If a ride cannot be exported, the request fails with its ID rather
than silently returning an incomplete daily file. No database changes.

## History overview UI

The main history list and year navigation now show newest years first. The
monthly links use the same rounded list styling. Summary cards use the existing
statistics totals and compact hour/minute units, including signed delays and
coverage notes; their underlying calculation and cache are unchanged.
The order of journeys within dates and the daily GPX export are unchanged.

Year filters use native controls, including a direct missing/present geometry
filter, which reads only a track-presence flag (the same predicate as the OSM
worker). The other existing filters are preserved, with less common controls
in an expandable section. The search matches multiple literal terms across
endpoints, train designations and operators, treating compact and spaced
train labels alike. Filtered lists show the match count instead of potentially
misleading full-year cards; each daily GPX still contains every ride of that
day. No database or Dockerfile changes. Run `prove -l t/history-view.t` for
search and presentation-unit regression checks. The isolated integration
tests cover native filter controls, actual track presence, year order and
statistics output.

## Planned maintenance – phase 5

- [x] Review history read paths and background worker polling; streamline
  period navigation for the private, resource-conscious installation.
- [ ] Review remaining deployment and maintainability issues separately.
  Prioritize demonstrated issues over speculative optimizations.
- [x] Replace manual static-asset release counters and versioned symlinks with
  a deterministic content-based asset version. Preserve browser caching,
  native theme switching, versioned autocomplete and PWA/offline behavior.
  Derive the version at build/startup, not on every request; handle existing
  service-worker clients and cached URLs during migration. Do not commit
  generated release artifacts. Keep the validation checks and document the
  new workflow. Deliver this as a separate patch after the review.
- [ ] Validate remaining changes with targeted offline tests and deployment
  smoke tests; use a dedicated test database for integration tests.

The history and statistics work from phase 4 is ready for its normal deployment
checks. No further history UI feature work is planned before phase 5 unless a
regression is reported.

### Phase 5.1 – history period summaries

The year overview previously queried the full statistics cache for each year;
month links made the same queries for each visited month. Cache misses also
locked the user's statistics, read journeys and computed delays/interchanges
that the links did not display. Both lists now use one grouped, read-only SQL
query per list on the journeys table, using the existing user/date index for
monthly bounds. Counts and distances exclude cancelled journeys; groups with
only cancellations are retained as before. Distances use the same stored
polyline/route/beeline fallback as the complete statistics. Grouping and month
boundaries use Europe/Berlin explicitly. Full statistics, their invalidation,
journey details, API output and existing assets remain unchanged. No cache
or schema migration is necessary. A hot cache may already have been cheap;
these changes reduce query round trips and unnecessary cache fills, not a
measured end-to-end speedup.

The existing work timer fetches live train data for active journeys, and
checks export requests and Träwelling sync separately; the OSM worker polls
for one queued job every five seconds and does not run routers if no job exists.
Leave those intervals and worker count unchanged until deployment measurements
indicate a problem. Separately verify that
account export files stored in public/tmp cannot be retrieved without
authentication; the /tmp denial route is present, but static serving and the
actual reverse proxy have not been tested. The separate asset step below
addresses the previously redundant service-worker precache.

### Phase 5.2 – automatic asset versions and offline cache

The Docker build runs `perl scripts/prepare-assets.pl` after copying the
application (not before the dependency installation). It hashes relative
frontend file names and SHA-256 contents plus the service worker and standalone
offline page, then publishes one immutable directory under
`public/static/_assets/<20-hex-digit-hash>/`. Application startup calculates
the same hash and prepares the directory only if absent, so source-checkout
users need no extra release step either. Copy publication is atomic; the
original source files remain available. No versioned symlinks, manually edited
counters, or committed generated directories remain. Generated folders are
excluded from Git and Docker build contexts; each image contains only its
current generated directory. For local non-Docker development, old generated
directories can be removed while the application is stopped. A source build
requires write access to `public/static` if its generated directory is absent.

The path-based hash preserves versioning for relative nested resources,
including manifest icons, Material Icons fonts and Leaflet images, even behind
a static-file reverse proxy. Theme switching and versioned dynamic autocomplete
use the same hash. A Backend-only update or a restart without changed asset
contents does not change it. Sass/minified source compilation is unchanged.
The older versioned paths no longer exist; reload tabs opened before migration.
The PWA manifest retains its original start URL and scope.

The worker registration URL includes the hash. It precaches only a small,
standalone public offline page (no external dependencies or user data), and
only intercepts GET navigations to provide this page on network failure.
Ordinary assets use the HTTP cache as before. Activation deletes old
`static-cache-v<number>` caches and obsolete travelynx offline caches, not
other caches. No database or private compose changes. Browser HTTP caches may
still retain old unused assets according to their normal eviction rules.

Run `prove -l t/assets.t`, `node t/service-worker-test.cjs` and
`node t/asset-theme-test.cjs` for deterministic
hash, immutable copies, references and simulated service-worker lifecycle
checks. The HTTP integration check is in `t/static-de.t`. For live smoke tests,
rebuild normally, open the history and map, switch theme, try autocomplete,
reload an installed PWA online, inspect its Cache Storage and simulate offline
navigation; restore online access and retry. The full runtime browser and
Docker deployment still need testing on the target installation.


### Phase 5.3 – Docker build context and private account exports

The worker previously generated account JSON in `public/tmp`, where the
separate web container needed access to the same file. Failed writes could
still mark an export complete. The date-based expiration also subtracted
calendar dates as integers. The authenticated direct JSON endpoint already
existed, but did not remove the account password hash.

All three account export routes now generate the same current JSON directly
for the authenticated user. The POST form retains CSRF protection. The export
excludes the password hash, sets a private no-store HTTP cache policy, and
keeps the existing account, backend, journey and in-transit data structure.
The download has a dated filename as before for account exports. There are no
temporary files, export jobs, shared volumes or new database migrations.
The old status and filename columns remain for schema compatibility and
are ignored. Direct exports execute in a web worker, which is appropriate
for this small private deployment; a very large archive can take longer and
consume memory while the response is generated.

The application denies legacy /tmp requests before static dispatch. Docker
excludes the old export directory, local deployment data, patch archives and
Git metadata from the build context. Non-Docker deployments (or deployments
with a separately mounted public directory) should remove obsolete generated
JSON exports from public/tmp and ensure their reverse proxy does not serve
that directory directly. Old export files are not automatically deleted from
the host. No private deployment config or Compose mounts are changed.

The expensive apt/CPAN dependency layer of the Dockerfile is unchanged.
Source-only patches reuse that layer if the Docker builder still has it and
the base image and dependency files have not changed. A reboot alone does
not normally clear the Docker build cache; builder changes, pruning or
different base image versions can invalidate it. No special build flags or
manual asset version updates are needed.


## Phase 6.1 – browser writes and OSM track consistency

The final review found that manual entry, template creation/deletion, journey
editing, and manual check-in forms included a CSRF token but did not check it
before saving. Some form-display routes also accepted the save action via GET.
State-changing form actions now require POST and validate the session token.
Privacy settings, webhook configuration, history insight settings and backend
selection also lacked this check; they now use the same form guard. Backend
selection rejects invalid and nonexistent IDs before changing the account.
The browser's existing /action AJAX endpoint also validates a session token
from the authenticated layout before running check-in, checkout, undo, or
deletion. Its JSON response contract stays the same; the /api/v1 token API is
not changed. Reload tabs opened before the update so they obtain the new
content-addressed JavaScript and layout. Single GPX and JSON geometry downloads
now use the same private no-store cache policy as daily GPX exports.

A changed route or boarding/alighting station could previously retain a
reconstructed OSM track for the old route. The route signature already used for
waypoint metadata and route reuse is now checked for these edits. If it differs,
only the affected journey's OSM reference is cleared, before deriving distances
and invalidating statistics in the same transaction. The original geometry row
is retained, including any references from other journeys. Name-only changes
with the same geometry signature, comment changes and ordinary time-only edits
do not detach tracks. If the route signature (including the ridden section)
changes, the journey is eligible for the existing missing-route calculation.
GPX uploads and backend tracks are not silently discarded. No database migration
or graph rebuild is necessary.

The authenticated and journey integration tests cover method/token enforcement,
track retention and detachment, shared geometry, and the download cache policy.
The standalone browser action test runs both the development and shipped
minified JavaScript. Full HTTP/SQL checks require a separate test database.

## Phase 6.2 – GPX import and journey restoration

The upload endpoint previously flattened every nonempty GPX track segment into
one polyline, even across unrelated rides. It then assigned every station to
its independently nearest vertex, which could reverse the marker order,
duplicate a marker or assign distant track points to a station. Partial uploads
unconditionally marked the first and last points as the endpoints.

The new GPX import helper accepts one continuous segment (GPX 1.0 or 1.1),
checks bounded coordinates and the existing 10 MiB / 200,000-point limits,
and matches stops in their actual order. Both endpoints must be close to the
corresponding first/last recorded point; intermediate stations can match a
projection between existing vertices. Matching minimizes the sum of squared
station offsets with strictly increasing track positions. The 1.5 km maximum
offset accommodates station-centre versus platform coordinates, but is not a
guarantee that a track follows a railway. The algorithm preserves the existing
coordinates (apart from consecutive identical points) and inserts markers as
needed. The work and candidate limits keep pathological inputs bounded. An
invalid, reversed, discontinuous or unrelated upload is rejected before the
stored geometry changes. A row lock and recheck protect against overlapping
route corrections or journey edits. GPX timestamps are still not used to
change journey times, and GPX export thinning remains 10 m.

Map rendering, distance calculation and GPX export share occurrence matching
for both full train routes and exact ridden segments. In particular, a partial
track starting on a later visit to a repeated station no longer uses the
first occurrence from the full route. Existing tracks are not rewritten or
bulk-recalculated; reupload affected partial tracks if needed.

Account JSON export now includes polyline source, source metadata and origin /
destination EVA identifiers in the same SQL query as the geometry. The CLI
import restores those fields and the checkout timestamp, fixes the old
destination-equals-origin bug for legacy exports, leaves empty tracks absent
and validates track coordinates. Valid saved OSM correction signatures are
rebound to the restored route if backend or station IDs change; MOTIS markers,
endpoints and routing-only via IDs are remapped with the source stops.csv.
Invalid or stale correction signatures are not re-signed. Older exports that
lack source information still use the legacy backend classification; no OSM
provenance is guessed. The command remains an account migration into a new
account, not a deduplicating merge or a complete database backup. There is
no schema migration or rail graph rebuild.

Offline tests cover ordered matching, sparse tracks, repeated stops, limits,
provenance and signature restoration. XML parsing tests depend on XML::LibXML.
The existing isolated-database suite exercises actual multipart uploads and
the account export/import command with a separate test account.

## Phase 6.3 – Background worker and final review

All OSM processors (the periodic service and direct CLI command) now acquire the
same PostgreSQL session advisory lock for a processing pass. The connection
holding that lock also claims jobs, updates their state and commits geometry.
It explicitly unlocks before returning the connection to the pool, even when
processing throws an exception. Failed lock acquisition/release discards the
connection. Recovery runs on each acquired pass, not just at service startup.
An abandoned job is requeued with fresh progress counters; previously committed
tracks stay intact and are skipped again. Only running jobs accept progress or
completion updates. Recheck the routing profile as well as stops, ride endpoints
and existing geometry before storing a reconstruction. The router, graph,
parallelism and timeout configuration remain unchanged.

The regular live worker previously returned from its entire invocation when an
IRIS train was missing from a departure/arrival board. It now skips that update,
continues with the other station and remaining journeys, and runs its remaining
background tasks. Its periodic SQL query selects only the required fields and
joins the history preference rather than fetching it separately for each user.
IRIS updates match the full train ID instead of the recurring train number.
The metadata helpers merge supplied top-level JSONB keys in a single statement
rather than reading and rewriting each entire JSON column. Saving a history
preference of zero works, and the settings POST returns its redirect immediately.
The annual review avoids a redundant full-year journey fetch. Authenticated
history JSON and CSV downloads explicitly opt out of caching.

Regression tests exercise the worker lock/error paths, missing IRIS trains and
metadata query contracts; the isolated PostgreSQL tests exercise the actual lock,
recovery, merge and cache-header behavior. No schema migration, new service,
dependency, asset change or graph rebuild is needed. The review does not remove
upstream transport modes, change account retention or schedule geometry pruning:
unused OSM geometry cleanup remains manual. Full DB integration and live provider
behavior still need verification on a suitable installation.

## After phase 6 – nightly reconstruction, failure details and live status

Schema v80 adds two fields to the existing OSM job table: bounded failure
details (up to 100 entries per job) and the nullable Berlin-local nightly date,
with a partial unique index for the latter. The migration does not rewrite
journeys or geometry. Old job results still display their original counts,
without retrospectively inventing failure details.

The dedicated OSM worker checks every five minutes for eligible missing tracks
from 03:00 until 06:00 Europe/Berlin. It only creates a job for an account with
a non-cancelled routable journey whose geometry is absent or empty. The
existing processing lock, active-job constraint, and new per-account/night
constraint protect against duplicates, including restarts and daylight saving
changes. A busy manual job is not interrupted. The usual worker processes the
nightly job with the configured parallelism and timeout, and all existing
tracks remain untouched. Unresolved tracks can be retried on subsequent nights.
If the worker/graph is unavailable throughout the window, the next opportunity
is next night. Jobs queued near the end of the window may finish later.

Nightly scheduling is enabled by default. To disable new automatic jobs, set
`TRAVELYNX_OSM_NIGHTLY=0` in the osm-worker service environment and recreate that
container. Existing queued jobs and manual route calculation are unaffected.

Each failed journey stores a safe user-facing reason and only the failing
station pair actually reported by the router (if available). The full router
diagnostics and unexpected exceptions remain in the server log. The summary
joins journey metadata by owner and ID; deleted journeys have no link.
The authenticated status endpoint renders the same result fragment as the
history page, with `Cache-Control: private, no-store`. The client polls every
two seconds while queued/running, stops completely when idle or finished,
pauses while hidden, retains its last valid display on network failure and
backs off before retry. A newly started nightly job is shown when the
history page is loaded again; there is no idle polling. There are no extra services or asset version numbers.

The standalone tests cover failure mapping, bounded progress writes,
nightly SQL predicates, real worker control flow with mock dependencies, and
the browser polling logic. The isolated PostgreSQL journey/authentication
suites cover the real migration, night window (including DST), duplicate
prevention, preservation of existing geometry and authenticated status HTML.
No SQLite graph rebuild or new dependency is required.


## Follow-up review – account retention and profile safety

For this private archive, verified accounts remain available after prolonged
inactivity. Maintenance still prunes expired unverified accounts and
password/email verification tokens and completes explicit account deletion
requests after 72 hours. Old inactivity notices no longer trigger deletion;
their database column remains for compatibility.

Profile updates now merge only public profile fields or private journey
templates at the PostgreSQL JSONB level. Public HTML is rebuilt on read from
the text source, not the previously persisted HTML, including in the profile
JSON response. Markdown formatting and HTTP(S) links remain available;
arbitrary tags/attributes and embedded images are not emitted. Profile writes
require POST and CSRF validation.

There is no schema change and no data migration. Journeys before 1991 are
outside the owner's requirements; no expanded date support or deletion of
existing historical data is planned.


## Follow-up review – consistency of journey edits

Resolve a unique station even after corrections to its journey timestamps.
For repeated stops prefer exact scheduled times, then exact actual times,
then untimed occurrences, without guessing between unmatched timed visits.
Reject new inconsistent endpoint/route combinations. Manual two-stop
journeys can replace an endpoint directly; longer routes need an explicit
valid stop list (existing unambiguous records retain their data). Timestamped
stop names are resolved before deciding whether endpoints must be inserted.

A uniform elapsed time shift of a manual ride shifts its existing timed stop
records by the same amount, provided it does not select another known ride
occurrence. Nonuniform edits do not invent intermediate times. Corrected
journey endpoints are displayed using the journey-level timestamps.

The edit form can change the quality of manual times. Editing a copied
schedule/estimate updates the corresponding copied actual time unless
independently changed; previously distinct actual values are retained.
Reclassification alone does not establish a zero-minute delay. A failed
edit rolls back and preserves submitted form values. Validation, changes,
OSM signature checks, distance updates and old/new period invalidation all
operate under the journey row lock.

Archived maps, distance and GPX use the same ordered marker matcher. Full
and ridden-only exact matches are preferred; a track with extra markers
can be used via unambiguous forward endpoint markers. Reversed or ambiguous
tracks are not used as ridden geometry. Preserve GPX/backend track rows even
when they cannot be matched. The ordinary map falls back to the stop list;
GPX export of a mismatched existing track still reports an error rather
than exporting misleading geometry.

No automatic data migration is needed. To refresh older stored distances
after this change, the existing maintenance command supports an explicit
`index.pl stats compute-distances --all`. It recalculates distances and
invalidates affected statistics without removing journeys or tracks.


### Review step 3: timed exports and statistics

- A single complete timestamp-pair selector is used by journey durations,
  GPX export and transfer statistics. Recorded times take precedence; if
  they are incomplete or reversed, use a complete planned interval. An
  incomplete pair cannot establish a ride interval, even if a time exists
  for the other endpoint in the other time basis.
- The day and year/month membership stays tied to the stored real departure
  in Europe/Berlin, using half-open local calendar intervals. Overnight
  rides remain assigned to their departure day. Gaps between two rides
  count as transfers only within the selected period and below 60 minutes;
  monthly transfer sums therefore need not equal the yearly sum across
  month boundaries. A ride with incomplete times blocks an inferred gap.
- Transfers sort by the effective complete interval and track the furthest
  arrival, so nested or overlapping rides do not invent waiting time.
  Travel minutes still sum individual rides and conflicts remain in the
  statistics JSON; underlying overlapping journeys and their timestamps
  are not changed. Daily GPX preserves separate tracks and sorts them by
  departure time, even if times overlap. No location points are silently
  deleted or shifted to resolve time conflicts between journeys.
- Delay displays and share text use the same time-quality/evidence rules
  as statistics; false JSON comparison flags must stay false when obtained
  as PostgreSQL text. GPX descriptions specify the time basis and retain
  distance-based interpolation and the existing 10 m thinning.
- Review averages exclude missing distances instead of treating them as
  zero; speed uses only distance/time pairs. Review calendar denominators
  account for leap years, and a ride with messages in both sources counts
  once. Statistics cache version 3 replaces old derived values on demand.
  No migration, automatic distance rewrite, or Docker change is required.

Regression coverage: `t/journey-details.t`, `t/journey-edit-logic.t`,
`t/history-consistency.t`, `t/gpx-export.t`, `t/history-periods.t` and
`t/journey-stats.t`. The latter requires an isolated test PostgreSQL DB.

### Review step 4: calendar navigation and ranked history

Year and month navigation use the same local departure calendar (Europe/Berlin)
as the period totals and daily GPX, independent of the PostgreSQL session
timezone. Single-digit and zero-padded month URLs select the same neighbours
and generate canonical two-digit links. Existing trips remain untouched.

Ranked history uses the shared time-evidence rules instead of raw SQL
differences: delay rankings include only valid comparisons, actual duration
requires a complete non-estimated recorded interval, and planned duration
continues to include timetable-only rides. Unknown data is not a zero-minute
delay. Evaluate slim statistics records first, then fetch destination names
and convert dates for at most 100 results. This scans the user's timing
records, but does not expand route or geometry JSON or load full history
objects. No ranking cache, database migration, new service, or Docker
dependency is needed. The review does not change the routing algorithm or
automatically delete any historical data.

Regression coverage: `t/history-view.t`, `t/history-periods.t` and the
isolated PostgreSQL/UI tests in `t/journey-stats.t`.

## Archive enhancements: GPX timing, quarterly rail updates, yearly review

- GPX keeps the same ridden section, 10 m RDP tolerance and unique increasing
  UTC seconds. Use matching ordered station occurrences as time anchors, from
  the same time basis as the journey endpoints. Represent a recorded dwell
  with arrival/departure points at the same coordinate. Missing, cancelled,
  inconsistent, ambiguous or locally impossible stop times do not move
  endpoint times or remove geometry. Without usable anchors, use the existing
  distance-weighted export. The description includes the number of usable and
  omitted intermediate anchors.
- The host updater `scripts/update-osm.py` uses the existing import container
  and a daily systemd timer. It checks the graph import age; a full update is
  due every three calendar months, with a seven-day failure cooldown. An
  explicit forced refresh is available. The read-only runtime mount, existing
  graph until successful validation, and all PostgreSQL journeys stay intact.
  No additional persistent container or Dockerfile changes. Install the timer
  once as described in `doc/setup.md`; a build alone does not enable it.
  The private deployment uses the regular `travelynx-osm-update.service`
  and `travelynx-osm-update.timer`, separate from the existing
  `travelynx-iris-update.service`. Existing units need no reinstallation.
- Annual review is a regular responsive dashboard instead of a carousel:
  monthly distances/counts, top boarding/alighting stations, public train
  labels, directional connections, records and delay data coverage. The
  existing year-end availability rule is unchanged. Review links sit above
  the ride list. New review labels are German for the private fork.
- HTML month/year lists select no route/messages JSON, limit user_data to
  timing/search fields, avoid check-in/out DateTime creation, and reuse equal
  planned/recorded dates. Filtered HTML no longer computes undisplayed
  full-year totals. JSON endpoints, detailed journeys, GPX and account
  exports retain their full data contracts. Annual review uses a separate
  compact projection including only needed messages and time-quality data;
  no per-stop station lookup or route parsing. No schema or cache-version
  change: stored aggregate statistics semantics are unchanged.
- `t/history-periods.t` covers a synthetic 5000-ride archive through mock
  query projections. This verifies logical transferred JSON size and
  matching statistics, not actual PostgreSQL wire traffic or runtime.
  On a dedicated test database only, set
  `TRAVELYNX_HISTORY_BENCHMARK=1 prove -l t/journey-stats.t` to additionally
  time the real full vs compact queries on 5000 synthetic rows inside an
  isolated schema/transaction. Do not execute against the production DB.

Final housekeeping: the OSM updater's test fixtures explicitly close their
SQLite connections (the transaction context alone does not close them).
The regression suite also covers the initial graph import. The documented
setup now uses the installed named systemd units, the host updater for
initial online imports, and the direct importer only as an offline
alternative. No runtime, schema, asset or Docker-image changes were
needed. Verify a real country import and its resource usage when the
automatic update is next due.


## Consolidated final review

- Sessions and non-public journey links are bound to the current password
  hash via separate HMAC domains. Existing browser sessions and old unsigned
  share links must be renewed after deployment. Password changes also revoke
  old sessions and share links. New API/registration/reset tokens use the OS
  random source; existing API credentials and pending mail links are not
  automatically rotated. Confirmation/reset expiry is checked at use time.
  Reset tokens are consumed atomically with the password update. Disabled
  email delivery no longer logs token-bearing mail contents.
- Cookie SameSite=Lax is explicit. On an HTTPS-only instance enable
  `secure_cookies => 1` in the local config. User-defined webhooks can be
  disabled or restricted to exact approved URLs; outbound redirects are no
  longer followed. If unrestricted webhooks remain enabled, the server can
  still connect to user-supplied HTTP(S) URLs, so this is not complete SSRF
  containment. For private installations disable webhooks unless needed.
- Escape untrusted JS message fragments, restore action buttons after network
  errors, and replace the bundled jQuery 3.4.1 with the locally available
  distribution version 3.6.1 (MIT). This is not a comprehensive third-party
  dependency vulnerability audit.
- Live checkout locks the matching check-in before updates and archive
  insertion/deletion. Worker expectations include the check-in timestamp.
  Correct destination-change handling for array-form stops and merge JSONB
  updates atomically. Backend geometry reuse is isolated from imported or
  corrected geometry provenance.
- OSM v8 prefers the full route but can reconstruct exactly the ridden
  interval if outside stops are unavailable or the full route is disconnected.
  The original ordered stop list and all ridden stops are preserved. Partial
  scope is explicitly recorded and checked for future corrections. No increase
  to parallelism or per-process timeout.
- Schema v81 adds `osm_reconstruction_retry` with journey deletion cascade.
  Known failures defer automatic retry for seven days unless routing input or
  graph generation changes. Manual retry is always available. Stored tracks
  are never overwritten by the reconstruction job. Existing track warnings use
  exact section validation on the detail page and a cached-distance hint to
  limit geometry reads in the archive and explicit reconstruction job.
- Daily GPX explicitly requests confirmation when it would include
  station-to-station straight lines. Export clients may pass
  `allow_station_only=1`; single-journey export remains compatible. Time
  anchors and 10 m simplification are unchanged.
- OSM graph updates monitor host free space during import and require a reserve
  before publication. Stop the named import container on failure. An explicit
  repair option allows replacing an unreadable graph; never force automatically.
  Migration commands use a separate PostgreSQL session advisory lock. CI now
  also targets PostgreSQL 16, installs cpanminus via the distribution package,
  and checks the new regressions. Versions of direct installed runtime
  dependencies are already listed by `scripts/check-dependencies.pl`.

### Dependency review and webhook defaults

- Webhooks are disabled by default, including the account endpoint and outbound
  delivery. Existing settings remain stored; explicit opt-in remains possible.
- Materialize 1.0.0 autocomplete and tooltips now render text rather than HTML;
  the remaining dynamic toast message is escaped. These are targeted local
  mitigations, not a replacement for a maintained vendor release.
- See [security-audit.md](security-audit.md) for known issues and the one-shot
  Docker/CPAN audit. No unattended dependency upgrade or scanner service.

### Optional synchronization and obsolete font assets

- Traewelling now requires explicit opt-in and both OAuth credentials.
  Disabled instances do not register the integration routes, run its
  synchronization command or query its per-user status during normal account
  and journey rendering. Existing links and historical schema migrations are
  retained for compatibility. The regular live-data worker is unchanged.
- Material Icons use the existing WOFF2 font; unused Roboto bundles and
  obsolete alternative icon font formats are removed. System text fonts,
  the frontend libraries and CSS layout remain unchanged. Asset hashes
  update automatically.
