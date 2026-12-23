# travelynx – Railway Travel Logger

This fork of [travelynx](https://finalrewind.org/projects/travelynx/) focuses on
building a detailed, self-hosted railway travel archive, including journeys
added long after they took place. Its priorities are historical journey entry,
accurate route geometry, meaningful travel statistics, and reliable operation
on modest hardware.

The original live check-in functionality, real-time transit data and support
for other public transport remain available. This fork is primarily tailored
to railway journeys and personal, long-term travel tracking.

## Key improvements

- **Historical journeys:** Improved manual entry and editing, reusable journey
  templates, and support for actual, scheduled and estimated travel times.
- **Rail route reconstruction:** Missing tracks can be reconstructed from a
  local OpenStreetMap railway graph. A dedicated background worker supports
  parallel routing, progress updates and nightly processing of missing routes.
  Routes can be corrected using intermediate waypoints and a preview before
  applying changes. Reconstructed routes represent the current rail network,
  not verified historical GPS tracks.
- **Maps and journey history:** A refreshed responsive interface, clearer
  station and route markers, journey duration, distance and speed summaries,
  improved statistics, and searchable, filterable history.
- **GPX import and export:** Simplified, timestamped GPX tracks for individual
  journeys or an entire day, suitable for applications such as Dawarich.
  Exports use 10-metre geometry simplification and interpolate timestamps
  using available station times; these are estimates, not GPS measurements.
- **Self-hosting:** A hardened non-root Docker setup, automatic asset
  versioning, optional automated IRIS station-data and OSM graph updates,
  and resource-conscious background processing.
- **Privacy and reliability:** Stronger session security, protected account
  exports, improved data integrity and backend error handling, and optional
  integrations such as webhooks and Träwelling disabled by default.

## Getting started

- [Installation and Docker setup](doc/setup.md)
- [Usage guide](doc/usage.md)
- [Rail route reconstruction and correction](doc/osm-correction.md)
- [Security audit and runtime checks](doc/security-audit.md)
- [Contributing](doc/contributing.md)

For the original project and its live public instance, see
[travelynx.de](https://travelynx.de).

## Development and testing

After building the local Docker image, run the integration tests with an
isolated test database:

```sh
bash scripts/run-integration-tests.sh
```

Never run the tests against a production database. Asset versions are
generated automatically from their content; no manual version increment
is required. Rebuild the Docker image after updating the source.

## Licensing

The original travelynx program code is licensed under the GNU AGPL v3.
HTML templates and Sass/CSS layout are licensed under the MIT License.
Individual file copyrights and license information are documented in the
file headers and [.reuse/dep5](.reuse/dep5). License texts are available
in [LICENSES](LICENSES/).

Preserve copyright notices, make modified program source available as
required by the AGPL, and set the `source` reference in `travelynx.conf`
to your fork when hosting a modified instance.

## Upstream

This project is a fork of travelynx. The original source is maintained at:

- [Codeberg](https://codeberg.org/derf/travelynx)
- [Finalrewind](https://git.finalrewind.org/derf/travelynx)
