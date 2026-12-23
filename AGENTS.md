# Working on this travelynx fork

## Scope and priorities

This fork is intended for a private, resource-conscious installation, primarily manually added historical train journeys. Preserve the existing UI and upstream functionality unless asked otherwise. Prefer small, reviewable patches over rewrites. The cleanup phases are complete; prefer concrete user-requested features. Do not remove upstream bus/tram/subway support merely because the owner does not use it. Do not add queue infrastructure or caching for mass imports without a demonstrated need. Historical journeys before 1991 are outside the requested scope; do not expand support for them or delete existing data. The deployment has a Celeron J3455 with four cores and 8 GB RAM; avoid extra persistent services.

## Project language

Use English for technical documentation, source comments, identifiers,
test descriptions, and developer/administrator diagnostics. Preserve
localized UI text, email content, existing user-visible error messages,
station names and test fixtures that explicitly exercise a locale or
Unicode. Do not translate strings used as routing failure contracts or
stored diagnostics without preserving compatibility and the UI language.
New user-facing text should use the existing localization mechanism where
appropriate. Maintain only de-DE and en-US catalogs; use American English
spelling. Preserve stored diagnostic strings and translate known messages at
the presentation boundary. Run the localization catalog and Perl tests. Keep language-only changes separate from functional changes.

## Architecture

- `lib/Travelynx.pm`: Mojolicious startup, helpers and HTTP routing.
- `lib/Travelynx/Controller/`: HTTP validation, rendering and redirects. `Traveling.pm` has the history/reconstruction endpoints.
- `lib/Travelynx/Model/`: PostgreSQL access. `OSMJobs.pm` owns reconstruction queue state; `Journeys.pm` owns persisted geometry, distance and statistics updates.
- `lib/Travelynx/Command/osmworker.pm`: dedicated worker. `osmroutes.pm` holds a session advisory lock for one pass, recovers interrupted jobs, claims and processes one job, launches external routers in small batches, and commits results in the parent.
- `lib/Travelynx/Helper/OSMConfig.pm`, `OSMProcess.pm`, `OSMRoute.pm`: OSM environment settings, bounded subprocess handling, and Perl/Python data conversion, respectively.
- `scripts/osm-rail-router.py`: Python routing and PBF import; local SQLite graph, read-only at runtime. Router v8 retains the bounded whole-route search (v6) and two-stop fast path (v5), with at most one retry using 24 rather than 8 nearest candidates per stop after a no-connection result. It can fall back to the exact ridden interval when an outside stop is missing or the full train route cannot be connected. The station radius, leg limits and worker timeout stay unchanged. It falls back to the existing per-leg solver on an invalid winner or working-set limit. Long two-stop routes and corrections with intermediate stops can be expensive when all platform candidates are searched. Preserve the regression tests and leg limits; see `doc/cleanup.md`.
- `templates/`, `public/static/`, `sass/`: server-side templates and layered CSS/JS (Materialize plus fork redesign). Keep the existing responsive design.

## Geometry and data integrity

- Route requests and Python results use `[latitude, longitude]`. Persisted travelynx polyline points use `[longitude, latitude, optional EVA station ID]`. Leaflet expects latitude first. Convert exactly once at the Perl/Python boundary and verify map and distance consumers.
- Keep full train-route occurrence order, including repeated stops; `get_route_indexes` selects the ridden section. Do not slice geometry without checking all consumers.
- GPX uploads accept one continuous nonempty track segment; do not join separate trips or gaps. Match stations in strictly increasing order, within the bounded station offset, and insert on-segment markers without modifying the track shape. Use the shared full/partial occurrence matcher for distance, map and export. Recheck route, ride endpoints and existing track under the journey row lock before storing a replacement.
- Existing backend, GPX and OSM tracks must not be overwritten by missing-route jobs. Recheck user ownership, route, start/end occurrence and existing geometry under a row lock before storing a new track. Only the parent writes PostgreSQL. All queue processing and geometry commits must use the connection holding advisory lock 782211; both the periodic worker and direct command use that guard. Release the session lock before returning the connection to the pool. Recovered jobs reset counters but keep committed tracks.
- `source = 'osm'` means reconstructed from today's rail graph, not an actual historical GPS record. New uploads use `gpx`. Preserve metadata. Never infer historical track authenticity from routing.
- Journey distance updates and stats cache invalidation belong to the same transaction. The per-user transaction advisory lock for statistics uses namespace 782212; acquire journey row locks before the stats lock, and never acquire journey row locks in cache computation. Cache JSON has a version; bump it when calculation semantics change. Preserve explicit distinction between timetable, estimated, and independently observed times.
- Queue uniqueness and state transitions rely on schema v77's partial unique index. Schema v80 adds a per-user/local-date nightly uniqueness index and a bounded failure-details array. Schema v81 adds retry state for unchanged failed journeys; manual jobs ignore the seven-day cooldown, and a route or graph change invalidates it. Schema v78 removed legacy swapped OSM geometries. Do not run that deletion again or introduce migrations for ordinary refactors. Never delete or reset production data for a test.

## Runtime configuration

`TRAVELYNX_OSM_RAIL_DB` (default `/var/lib/travelynx/osm/rail.sqlite`), `TRAVELYNX_OSM_PARALLEL` (1–3, default 2), `TRAVELYNX_OSM_TIMEOUT` (1–3600 seconds, default 600) are defined in `OSMConfig.pm`. The OSM worker also checks for missing routable tracks in the 03:00–06:00 Europe/Berlin window, at most once per five minutes; only one nightly job per user/day can be created, with no job if there is nothing to reconstruct. `TRAVELYNX_OSM_NIGHTLY=0` on the OSM worker disables automatic scheduling. Existing tracks and manual requests remain protected. Preserve compatibility with older SQLite graphs and indexed graphs. The external router uses GNU `timeout` and `nice +5`; two simultaneous routes are appropriate by default. Configuration and the graph are mounted separately from the source image. Do not edit the user's private config or Docker Compose files in a generic patch. Avoid adding dependencies or updating the Dockerfile without a concrete reason.

Optional instance templates live in the Docker administrator mounts
(/local, with /app/local as a legacy fallback). Never replace the built-in
`templates/privacy.html.ep` account-settings form with a privacy-policy
template. Only expose optional imprint/terms links when their regular
templates exist. Keep private config mounts read-only and use
`create_host_path: false` in Compose file bindings.

The owner manages deployment backups externally. Do not introduce a
separate backup implementation into this fork.

## OSM job status

Record failure details atomically with the processed/failed counts (limit 100 entries per job). The status view joins only journey display fields scoped to the current user; it is a read-only authenticated no-store endpoint. Unknown router errors stay in the server log. Never fabricate a failing leg for a timeout or unknown stop indices. Poll only while a queued/running job is shown on the visible history page (2 seconds active, no idle polling) and share the same server-rendered result template.

## Live worker

The regular worker selects only active train identifiers, backend flags, timestamps and the user history preference. Preserve these fields and avoid loading archived geometry in the polling query. IRIS missing-train results skip only the affected departure or arrival update, not the whole worker pass. Updates from fetched IRIS data must match the unique train ID, and metadata patches use atomic top-level JSONB merge with the existing train-ID predicate where available.

## Browser writes

All state-changing browser actions (manual journey creation, templates, edits, manual check-in, privacy/webhook/history settings, backend selection, and AJAX check-in/checkout/undo/delete) require the session CSRF token. GET routes may display a form, but must not execute a write even if an action parameter is present. The authenticated layout supplies a masked token to the JavaScript client. Keep the existing JSON success/error contract of /action, and keep both the readable and minified script in sync. The separately token-authenticated /api/v1 endpoints are unchanged.

When editing a journey's stops, endpoints or times, detach an OSM track only if its route signature no longer matches. Do this under the same journey row lock and transaction as the edit and distance/cache update. Do not delete the underlying shared geometry or detach GPX/backend tracks. Resolve exact timed occurrences before untimed ones, allow a unique station despite corrected timestamps, and reject newly ambiguous/reversed ridden sections. The shared geometry matcher may fall back to unique forward endpoint markers only; archived distance, maps and GPX must use the same matcher. Manual time edits preserve independent real times, synchronize previously copied timetable/estimate values, and never manufacture delay comparison evidence. Use `stats compute-distances --all` for an explicit full refresh of stored distances (no automatic migration).

## GPX and statistics

`journey_time_pair` is the shared complete-interval selector for duration,
GPX timestamps and transfer statistics. Prefer the valid recorded pair;
fall back to the complete planned pair, never mix endpoints. Delay evidence
is independent of the duration fallback and respects explicit time quality
and JSON boolean comparison flags. Daily GPX uses separate tracks sorted by
exported start time; do not shift times or discard overlapping journeys to
make a globally increasing stream. Keep the 10 m export-only RDP thinning.

Calendar grouping still uses stored real departure (Europe/Berlin), with
half-open periods. Transfers are gaps under one hour between known intervals
within the selected period, not gaps inside overlapping intervals or across
an intervening ride with missing times. The recorded travel-time total is
still the sum of individual durations. Average speed uses only rides with
both distance and duration; average distance excludes missing distances.
Version the derived statistics cache when these semantics change.

## Account retention and profiles

Verified accounts are never automatically deleted because of inactivity. Keep
the maintenance command's pruning of expired unverified registrations,
password/email tokens and explicitly requested account deletions. The old
deletion_notified column remains for schema compatibility. Do not run
maintenance on the production database as a test.

Public profile HTML must be derived from the Markdown source, even for
existing records. Only known formatting tags and absolute HTTP(S) links may
be emitted; no raw HTML or remote images. Private journey templates share the
profile JSONB field, so write only the caller's top-level keys using an atomic
merge. Never expose template data in public profile responses.

## Account exports

Full account JSON exports are generated directly by the authenticated web request, not by the background worker. Keep the existing import format, exclude password hashes, use `Cache-Control: private, no-store`, and do not write personal data into the public document root. Older export URLs remain authenticated. Do not copy deployment data or legacy export files into the Docker build context.

Account exports include geometry provenance, source metadata and the stored origin/destination identifiers in the same query. Preserve them on CLI restore and rebind only verified OSM correction signatures after station/backend ID remapping. Legacy exports without provenance retain the backend default. Import into a separate empty account, not as a deduplicating merge.

## Assets

Asset versions are content hashes prepared by the Docker build (or automatically when starting from a source checkout). Never bump a version by hand or commit generated `public/static/_assets/` directories. Keep nested CSS, manifest and Leaflet URLs relative. When editing source JavaScript used in production, also regenerate its checked-in minified file as before (`scripts/asset-rebuild` for CSS/JS compilation). The service worker caches only the standalone offline page; normal assets use the HTTP cache. Run `prove -l t/assets.t`, `node t/service-worker-test.cjs` and `node t/asset-theme-test.cjs`.

## Final review safeguards

Authentication stamps and HMAC share links are credential-bound; do not
reintroduce predictable tokens or derive a private link from publicly visible
journey data. Token consumption and credential changes are transactional.
The live checkout locks the active row and checks its identity before writing.
Never hold a new transaction across a network request. Failed explicit route
reconstruction may report incompatible existing geometry but must not delete
or replace it. The daily GPX warns before exporting station-only geometry.

## Checks and delivery

From the project root:

```sh
python3 t/osm-router-test.py
python3 t/osm-update-test.py
perl t/osm-process-test.pl
perl t/osm-parallel-test.pl
prove -l t/security.t t/osm-contract.t t/osm-correction.t t/osm-worker-lock.t t/osm-diagnostics.t t/osm-diagnostics-worker.t
prove -l t/worker-data.t t/work-iris.t
prove -l t/gpx-import.t t/gpx-export.t t/journey-restore.t
prove -l t/profile-content.t t/journey-edit-logic.t
prove -l t/assets.t
node t/service-worker-test.cjs
node t/asset-theme-test.cjs
node t/action-csrf-test.cjs
node t/osm-job-status-test.cjs
```

Full Perl integration tests (`prove -l t`) require the project's CPAN dependencies and a **dedicated test PostgreSQL database**. Several tests create/drop test schemas. Never point them at production. `.github/workflows/perl.yml` runs CI. `t/authenticated-de.t` tests the real queue lifecycle and authenticated account exports against the migrated schema. See `.github/travelynx.conf` for test configuration.

For every patch: inspect `git diff --check`, test `git apply --check` against the user's exact baseline, deliver a ZIP if useful (retain symlinks), list actual test results and limitations, and include a short server smoke-test plan. Prefer one concern per patch. Avoid unrelated configuration changes. Do not claim real-network performance or full integration results based solely on synthetic/offline tests. When regressions occur, compare to the last known working revision before optimizing further.

## Archive enhancements

GPX export anchors intermediate stops by ordered marker occurrence, using
the same time basis as the complete journey interval. Preserve known
arrival/departure times at the same station coordinate; omit unusable
anchors instead of shifting the journey or removing retained geometry.
The host-side OSM updater is optional deployment automation using a
systemd timer, not a persistent service. The private deployment uses
`travelynx-osm-update.service` and `travelynx-osm-update.timer`, separate
from `travelynx-iris-update.service` (see `doc/setup.md`).
It imports into a staging directory
and validates before replacing the local graph; keep runtime mounts read-only.
The three-month interval is measured from the successful import date.
HTML history and review use explicit compact queries; full JSON/API,
detail and export callers must keep their original projections.
Keep SQLite test fixture transactions and connection lifetime separate;
close connections even after successful commits.

## Local security and real-graph regression checks

`scripts/check-cookie-secrets.pl` checks the deployed configuration without
printing secrets or changing them. Check all verification keys; a format
check is not proof of cryptographically random generation. Never copy real
secrets into fixtures or logs.

`scripts/osm-route-regression.py` runs known public station routes sequentially
against the mounted read-only graph; no user journeys or DB writes. Use public
illustrative station routes resolved from local IRIS; keep private travel
records out of fixtures and documentation. Run the synthetic harness tests with
`python3 -B t/osm-route-regression-test.py`; keep real-graph runs separate from
CI and run them on the idle deployment after routing or graph changes.

## Isolated integration and deployment security checks

Use `bash scripts/run-integration-tests.sh` after building the intended
test image. Keep the explicit unique Compose project, isolated database,
internal network, configuration guard and project-specific cleanup.
Never use the deployment stack for schema-creating tests. Python mock
runner and proxy checks are separate offline CI tests.

Do not construct account email origins from request/forwarding headers.
Preserve the HTTPS Secure-cookie default and explicit HTTP development
override. Dynamic private pages use no-store; retain normal caching of
public immutable assets. Use `scripts/check-reverse-proxy.py` against
the deployed HTTPS origin and verify proxy trust on the host. Never
assume that external checks prove the internal proxy/firewall setup.

Live backend errors must not overwrite previously recorded checkout
data. Keep synchronous worker passes outside a running Mojo IOLoop;
do not overlap scheduled passes after slow backend requests.
Frontend-library modernization remains a deferred separate task.

Traewelling synchronization is opt-in (`disable_traewelling => 0` plus
both OAuth credentials). Keep its routes, user-status lookups and worker
entry point inactive when disabled; retain existing stored links and
upstream migration history. Material Icons use WOFF2; system text fonts
and the existing frontend libraries remain unchanged.
